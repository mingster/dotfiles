---
name: muggle-audit
description: Muggle (麻瓜) audit that reduces overwhelm on a product surface for non-technical users, from a green Area Gate and two code-blind muggle walks to an owner decision and tickets. Use with /muggle-audit, "麻瓜分析", "麻瓜檢查", "reduce overwhelm", or "simplify <area> for non-technical users".
---

# Muggle audit

Run by the coordinator, in order. The Audit asks one question: is this area too hard for a muggle? A muggle (麻瓜) is a smart, busy person on their first day with the product who knows no SaaS jargon. It is the third test of Gate, Walk, Audit (`~/dotfiles/templates/agent-team/docs/agents/team.md`, Testing standard). Product facts come from the project's `docs/agents/team-facts.md` and the audit issue.

## Phase 1: Scope and persona

Open one audit issue that states:

- **Surface:** the screen or journey, with its start point and the moment the user has succeeded.
- **Persona:** one persona card from the project's `docs/agents/ui-walk-facts.md` (a first-day merchant or a first-day customer, their trade, and what they came to do). Audit two cards only when both use the surface.
- **Platforms:** each client in scope (iOS, Android, chat app, web), and each one left out with the reason. An embedded or mini-app webview the project ships (such as LIFF) is always in scope when it shows this surface: its interface differs from Web, iOS and Android. Web is an extra surface, never a replacement for a phone the product ships on.
- **Jobs:** the jobs the persona came to do, in their words.

Take what the request and repo already answer. Done when both muggles could start from the persona, the jobs and a device alone.

## Phase 2: Area Gate, stop if red

Have `qa-sdet` run the project's Area Gate command for this area, named in `docs/agents/team-facts.md`. It is scripts only and answers "is it broken?".

- **Red (broken function): stop.** Nobody audits a broken screen. File the failures, fix them, and run the gate again.
- **Warnings** (anything short of broken function) do not stop the audit. Report them to Elon and the owner.
- **Override:** only with an issue number that names who accepted the red result and why, written on the audit issue.
- No Area Gate command in the facts: stop and tell the owner. Never audit without one.

Then `qa-sdet` stages the Audit: the build installed on a real iOS Simulator and Android Emulator, a **Day-0** store (empty, minimal settings) and a **rush-hour** store (busy, slow connection), and signed out devices.

## Phase 3: Two blind muggles, one after the other

Start Muggle #1, and start Muggle #2 once #1 has reported, because #2 reuses its screenshots. Start each `muggle` worker with `~/dotfiles/script/worker-startup.sh --run <run> --spec <brief file> --title '#<issue>|muggle' --agent <agent> --model <id> --worktree-path <scratch folder>`, each in its own fixed scratch folder outside any repo (`~/muggle/walk-1` and `walk-2` on that host). Reuse those two for every audit, with one subdirectory per audit named in the brief and earlier ones moved out first. Never run `orca repo add` for a new folder per audit.

- **Two model families.** Muggle #1 runs on Antigravity `gemini-4-neon-high` and Muggle #2 on Claude Opus medium (`--agent claude --model opus`), never Sonnet, a light model or Grok: queue when one is not free (owner 2026-12-28, #3147). The read hook holds only the Claude muggle (#1940), so Muggle #1's blindness rests on its brief and its empty folder: give it nothing else.
- **Blind brief.** Each gets the persona card, the jobs, the device, the sha and the test values. No code, PR, issue, diff, spec or expected answer, and neither sees the other's report. `sales-marketing` and `ux-uat` do not audit.
- **Screenshot reuse (owner 2026-12-28, #3147).** Muggle #1 saves clean, unmarked PNGs of every screen and state it visits in `screenshots/` in its audit subdirectory, apart from its report. Before you start Muggle #2, copy only those PNGs into `shared-screenshots/` in Muggle #2's audit subdirectory and name that folder in its brief. Copy the files, never link them: the read hook refuses anything outside its own folder. Check that no file name or image gives away a finding, and never copy the report. When the folders are on different hosts, copy across hosts first.
- **Real screens only.** Muggle #1 walks the Simulator or Emulator itself. Muggle #2 uses the shared PNGs as much as possible for layout, words, spacing, density, truncation and states, and drives the live app only for interactive flows, forms, error states and views they do not show. No code reading, and no screenshots from anyone but Muggle #1.

Each muggle reports, for every platform in scope:

1. **Both slices:** every job once on the Day-0 store and once on the rush-hour store. Muggle #2 may cover a screen from the shared PNGs.
2. **Scoreboard (before):** taps and screens each job took, per slice.
3. **Friction and dead ends:** every step that stalls, loops or hides the next action, with before and after screenshots.
4. **Words:** each jargon or anxiety trigger quoted letter for letter, beside the words the persona would use.
5. **Fat-finger and undo test:** on every screen that saves, sends or deletes, tap the wrong thing, then try to take it back. Say what happened.
6. **Sketch:** the screen as the persona wishes it were, in plain words or boxes: what to see first, what to hide until later.
7. **Three changes** that would help most, ranked, each with the pain it removes.

Done when both reports cover every item for every platform in scope. Send an incomplete report back to its muggle.

Once a report is validated, always close its muggle with `bash ~/.claude/skills/orca-team/worker-pane-close.sh --release <dispatch_id>` (`--environment <host>` for a paired host), and hide any one-off inactive muggle folder with `orca repo hide --repo <id>`. Its files stay on disk.

## Phase 4: Synthesis and owner decision

1. `qa-sdet` repeats every finding on the device and checks every claimed bug and every step proposed for removal against the code. Drop what cannot be repeated. A step the backend requires is deferrable only with the change that makes it optional.
2. Build the parity table (one row per step, one column per platform) and the **scoreboard (after):** taps and screens per job in the proposed flow, beside the before numbers.
3. **Archetype check:** walk the proposed flow on paper for every store archetype the facts list (such as cafe, salon, court). A cut that breaks one archetype is not a cut.
4. Where the reports conflict, pick one side and give the reason, or make it a decision for the owner.
5. Run `~/dotfiles/script/owner-decisions.sh <owner/repo> <issue>` and apply any answer it prints. Exit 2 means the check failed: fix that before you ask.
6. Send the owner ONE concise brief in Traditional Chinese (Taiwan), in everyday words:
   - The scoreboard, before beside after, and the sketch.
   - Parity gaps between platforms.
   - Real bugs, confirmed in code.
   - Proposed cut: Day-0 steps beside deferred steps (target at most 3 to 4 Day-0 steps).
   - Numbered decisions, each lettered: A is your recommendation and the default, with one line of why, and B is the alternative with its cost.
   - A one-shot reply that approves every A (for example 「全部照 A」).

Wait for the owner's explicit answer. Silence approves nothing. Record the answer on the issue as an `Owner decision` comment, and post both reports there. Confirmed bugs that need no product decision can go to triage now.

## Phase 5: Spec and tickets

Only after the owner approves, dispatch `architect-pm` with the issue, both reports and the recorded decisions to write `docs/intent/<YYYY-MM-DD>-<slug>/{intent.md, spec.md, tickets.md}`:

- The commit carries an `Owner-approved: <name> <date>` trailer naming that approval.
- The spec covers the approved choices only, and lists the rejected and deferred ones as out of scope.
- Tickets follow a safe cross-client rollout order: backend changes that old clients tolerate first, then each client, then removal of the old path once no supported client uses it.

After that PR merges, run `/to-tickets` on `tickets.md`. Done when every approved decision maps to a filed ticket, linked from the audit issue.
