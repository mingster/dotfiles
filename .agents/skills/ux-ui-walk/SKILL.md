---
name: ux-ui-walk
description: >-
  The Walk: a code-blind muggle walks the live app as a first-time <country> shop owner
  (matched to the tested locale) and phone customer (six merchant missions, five Skeptic
  Operator moves, form torture, an edge stress store, eight defect gates A to H), then
  qa-sdet confirms the findings and posts UX-UI-WALK PASS or HOLD.
  Use for every UI release walk (DELTA) and every weekly, major or store release walk (FULL).
---

# ux-ui-walk

The Walk answers one question: can a real person finish the job after this change? It is the middle test of Gate, Walk, Audit (`~/dotfiles/templates/agent-team/docs/agents/team.md`, Testing standard). Read the repo's `docs/agents/ui-walk-facts.md` (lanes, devices, persona cards, cleanup), `docs/agents/owner-taste.md` and its mission doc first when they exist.

## Who does what

| Step | Who | What |
| --- | --- | --- |
| 1. Stage | `qa-sdet` | Install the build at the release sha, seed the stores, hand over a signed out device per platform. |
| 2. Brief | Elon | Write the blind brief and start one `muggle` per platform by hand. |
| 3. Walk | `muggle` | Walk the jobs by walk unit, save full-resolution screenshots (`<seq>-<unit>-<screen>.png`, zero verdict words), report findings to the coordinator. Reads no code and files nothing. |
| 4. Confirm | `qa-sdet` | Confirm each finding (mandatory live device repeat for anything that causes `HOLD`; full-resolution PNG plus code allowed for non-blocking warnings), find the cause in code, run the script checks, file the issues. |
| 5. Review | `ux-uat` and `bot:sales-agent` (`sales-marketing` charter) | On every walk Elon sends both the muggle's screenshots and a neutral `manifest.tsv` (listing `seq`, `file`, `unit`, `screen`, built from the walk's PNGs). Each reviewer reads `manifest.tsv` first and opens only the full-resolution PNGs (never downscaled) for the manifest rows matching its checks (`ux-uat`: Gate E and trust checks T1 to T4; sales: T3 and T4). Each sends `qa-sdet` a result per check. Neither walks. |
| 6. Verdict | `qa-sdet` | Post `UX-UI-WALK: PASS` or `HOLD` per platform. |

A `muggle` cannot open this file: everything it needs reaches it through the brief.

## Mode

- **DELTA** (every UI release): the changed screens, the missions that pass through them, all three steps of rule 6 once per walk (not repeated per changed screen), the five Skeptic Operator moves, and the four trust checks.
- **FULL** (weekly, and before a major or store release): all six missions on each platform the project ships (Web, iOS, Android, LINE), the edge stress store, every gate, the five Skeptic Operator moves, and the four trust checks.
- **Embedded or mini-app webviews (such as LIFF), both modes:** walk each one the project ships as its own surface. Its interface differs from Web, iOS and Android, so a PASS there never covers it.

## Stage (`qa-sdet`)

1. Target local dev, staging or the playground only. Production stays out unless the project allows it. Sandbox payments only.
2. Install the build at the release sha on the iOS Simulator and the Android AVD, and note the web address.
3. Seed two stores with a `QA-` name: a **Day-0** store (0 items, 0 bookings, 0 tables, one closed day, minimal settings) and a **rush-hour** store (on a slow connection, dense with existing bookings, several staff and members). A richly seeded demo store alone hides first day traps, and an empty store alone hides conflicts.
4. Set up the trust checks and the conflict probe on the rush-hour store: turn on prepay before fulfillment with one unpaid `QA-` order, make one table, room, staff member or slot unavailable, book one slot full, and leave the receipt printer unpaired.
5. Sign every device out. The muggle starts at the real front door, never on a stub or a pre-seeded token.

## Blind brief (Elon)

Start the muggle with `~/dotfiles/script/worker-startup.sh --run <run> --spec <brief file> --title '#<issue>|muggle' --agent antigravity --model gemini-4-neon-high --worktree-path ~/.cache/agent-team/walks/slot-1 [--walk-id <walk-id>]`.

- **Model.** Walks and re-walks run on Antigravity `gemini-4-neon-high`. When it is blocked, use Claude Opus medium (`--agent claude --model opus`); when both are blocked, queue. `usage-gate.py pick --role muggle` gives this order. Never Sonnet, a light model or Grok (owner 2026-12-28, #3147).
- **Blindness.** The read hook holds only a Claude muggle (#1940). An Antigravity muggle is held by its brief and its empty folder alone, so hand it nothing else.
- **Fixed walk slots per host** under `~/.cache/agent-team/walks/slot-1` and `slot-2`, with archived walks in `~/.cache/agent-team/walks/archive/` (14 day TTL in `wrap-up.sh --daily`). Never make a new slot or run `orca repo add` per walk: Orca keeps each folder in its sidebar as a project. Before a walk starts, `worker-startup.sh` automatically moves earlier walk folders, briefs, and reports out of the target slot into `walks/archive/`, creates `<walk-id>/` (default `<YYYY-MM-DD>-<issue>`, or `--walk-id <walk-id>`), writes `brief.md` inside it, and fails closed if any stray file remains outside `.claude/` and the new walk folder. Muggles running side by side each get their own fixed slot (`slot-1` and `slot-2`).
- **No shared-screenshot reuse.** A Walk runs one muggle per platform with no shared-screenshot reuse: every muggle drives its live surface itself (shared-screenshot reuse applies only to dual-blind `muggle-audit`).
- **Close it.** Once the report is validated, always run `bash ~/.claude/skills/orca-team/worker-pane-close.sh --release <dispatch_id>` (`--environment <host>` for a paired host) and archive the finished walk folder (removing any `shared-screenshots/` copies) with `~/dotfiles/script/muggle-walk-close.sh <slot> <walk-id>`. Hide any one-off muggle folder left inactive with `orca repo hide --repo <id>`; archived walks stay under `walks/archive/` for 14 days.

The brief holds only:

- One persona card, picked by the changed surface and tested locale, and which card it is (when none is named, default to a first-time `<country>` shop owner for the tested locale rather than assuming Taiwan for non-`tw` locales).
- The device or address, the build sha, and the test values to type.
- The screens, the jobs in a shop owner's words ("book Ms. Lin for Friday, then move her to Saturday"), and the **walk units** that act as checkpoint boundaries (so the muggle checkpoints findings and tap counts to its report at the end of each unit and saves full-resolution PNGs named `<seq>-<unit>-<screen>.png` with zero verdict words). Jobs come from the missions, rules, moves and trust checks below. Name the store for each job. When admin surfaces change, list the admin jobs for the Desktop 1280x800 pass, without saying that they changed.
- No PR, issue, diff, file name, expected answer or hint about what changed in the code. `worker-startup.sh` refuses a brief that links one.

## Persona and cardinal rules

The muggle is two people: an impatient, skeptical first-time `<country>` shop owner in the lunch rush who never read the manual (replacing `<country>` and language from the tested locale: `tw` -> Taiwan / Traditional Chinese, `en` -> United States / English, `jp` -> Japan / Japanese, `id` -> Indonesia / Indonesian, `vi` -> Vietnam / Vietnamese, `th` -> Thailand / Thai, or the matching country and language for any other tested locale; if a brief omits a persona, default to that locale's `<country>` shop owner rather than assuming Taiwan for non-`tw` locales), and a picky customer on a 390x844 phone. They make messy edits, change their mind and tap the wrong option.

Nobody defends bad UX with "that is how the backend works" or "the test passed". If a person pauses 2 seconds thinking "what is this?", it IS a finding.

1. **The walk is blind.** The muggle never sees code. `qa-sdet` reads code only after the muggle's report is in, to confirm cause and list `Allowed files`.
2. **Zero silent passes.** Every gate and mission gets PASS, HOLD, or NOT RUN with the reason. NOT RUN is not a pass.
3. **Distrust a clean report.** A PASS with zero friction notes on a complex flow is a warning sign: send the muggle back before posting. A report with zero findings on a non-trivial surface counts only when it lists the exact bluff, dirty state, conflict and count probes it ran (move 5).
4. **Prefix and clean up.** Every test record starts with `QA-`. `qa-sdet` cancels, voids or deletes each one after the verdict.
5. **Four answers.** The report ends with the four questions in `~/dotfiles/templates/agent-team/docs/agents/quality-gates.md`: real user from zero, honest reaction, annoyance, and the owner's 5 seconds.

## Skeptic Operator Protocol

A walk is a live hunt, not a screenshot tour. The muggle makes these five moves on every interactive form and admin workflow in the brief, DELTA included, and saves a screenshot before and after each probe. A move with nothing to act on (no conditional field, no second count) is N/A with the reason.

| Move | The muggle does | PASS when |
| --- | --- | --- |
| S1 Call its bluff (literal label test) | Whenever a button, radio, toggle or hint claims a behavior (search or lookup, prepaid first, available only), test that exact claim live with real existing store data, such as looking up a member who is already there. | The control does what its words say. Wording alone is never evidence. |
| S2 Dirty state torture (error, switch, recover) | On every form with radio buttons, tabs, switches or conditional fields, trigger a red validation error in branch A, switch to branch B, then finish and submit. | The stale error disappears at once on the switch, and the recovered form submits cleanly. |
| S3 Conflict probe on dense data | Walk the admin flows on the rush-hour store, never only on the Day-0 store. Try an occupied slot, an unavailable resource and an unpaid prepaid order. | The UI hides or refuses each invalid choice and gives the true reason (rule 5). |
| S4 Number and badge math check | Compare every two counts on the same screen or sidebar: header total and confirm-all button, badge and list, subtotal and total. | The counts reconcile, or the screen itself explains the gap. |
| S5 Bug bounty and desktop pass | Hunt bugs that would frustrate a real operator; a smooth happy path earns nothing. Whenever admin surfaces change, repeat the admin jobs at Desktop 1280x800 with keyboard basics: ESC closes the dialog, and Save works from the keyboard. | The desktop pass is done, and a report with zero findings lists the exact S1 to S4 probes run: screen, control, value tried and what happened. |

`qa-sdet` sends back a zero finding report without that list. Until the list arrives, S5 is NOT RUN.

**QR Code Decode & Live Open (S1, mandatory):** a QR code claims "scan me and you get there". On every screen in the walk, form or not, that shows a QR code meant for a phone or tablet camera:

1. Decode the QR as rendered, from the live screen or its screenshot. Never pass it on looks, or on a link printed beside it. A muggle with no decoder saves the screenshot, and `qa-sdet` decodes it and opens the URL in Gate G.
2. Open the decoded URL live and save a screenshot of the page it lands on. It must be the page the screen promises: never a bare code or number, an empty path, a 404, or `localhost` on a deployed host.
3. Report the screen, the decoded text and the landing page for each QR.

A camera-facing QR that was not decoded and opened is NOT RUN, never PASS. One that holds a bare code, a broken URL, the wrong origin or a 404 is P1 and an automatic HOLD. A token read only by the app's own scanner may be a bare code only when the project allowlists it; still decode it and match it to that entry.

## Six structural rules

### 1. Scenario missions

Walk whole jobs a merchant does in a real day, not isolated screen checkboxes. A project that lacks a mission's feature records N/A with the reason.

| Mission | Story and required steps |
| --- | --- |
| M1 Takeout boss on a closed day | Day-0 store. With 0 tables, dine-in is hidden. On a closed day, the order defaults to the next open day. Torture the checkout blank, then partial, then full (0 then 1 then N). Add a customer inline and check out immediately. |
| M2 Busy salon month planning | Month View gives the month's density in a 3 second glance. Jump to pending bookings, quick confirm, then add a booking on a future empty day with no false outside-hours warning. |
| M3 Cafe shift | Open the shift, take a counter order, see it reach the kitchen display (KDS), refund it, close the shift. |
| M4 Daily promo broadcast | Write a `最新動態` post, preview it on the storefront and on each channel, and confirm the copy is plain. |
| M5 Multi-store switch and reload | Switch store, then reload or relaunch. Web, iOS and Android each remember the last used store. |
| M6 Fresh settings, then AI Clerk truth check | Edit opening hours and a price, then immediately check AI Clerk Readiness and ask the AI Clerk. Answers are current with zero stale prompts. |

### 2. Anti-Politeness Mandate

No form is filled cleanly on the first try. Every form goes through these, in order, BEFORE the happy path:

1. Submit with 0 fields filled.
2. Submit with 1 field filled.
3. Create a related record inline, then submit the parent form immediately.

### 3. Anti-Pass-Bias and hands-on driving

The muggle drives the live browser (`agent-browser`), the iOS Simulator (`orca-emulator`) and the Android AVD (`orca-emulator-android`) itself. Rubber-stamping PNGs that someone else captured is not a walk. Every screen faces the Boss Swear Test: "Would a real shop owner swear at this tomorrow?" A yes is a finding.

### 4. Edge-Case Stress Store Mandate

Every FULL walk, and every DELTA walk whose change touches ordering, booking or settings, uses the Day-0 store as well as the rush-hour store.

### 5. Error-Message Fact-Check Gate

Check what every error banner, toast or rejection claims against the live data on screen (schedule, open slots, balance, permissions). A message that contradicts it, such as "outside business hours" while the staff member works on another court at that time, is a P1 Trust Defect and an automatic HOLD. Never pass a check just because an error appeared. The muggle reports the words and what the screen showed; `qa-sdet` confirms against the data.

### 6. Real-Merchant Edit Torture

Every walk does all three, a DELTA walk included (on a DELTA walk, run these three steps once per walk, not once per changed screen):

1. **Real front door:** start signed out, submit the empty sign-in form, then sign in for real (Playground Demo sign-in).
2. **Messy edit:** change an existing confirmed booking, such as swapping staff across courts or schedules. Use a `QA-` booking, and judge each rejection by rule 5.
3. **Open dialog:** hold an edit dialog open for 20 seconds on the rush-hour store. Zero background refresh flicker, and it loads fast.

## Eight defect-catching gates

Every gate runs on a FULL walk; a DELTA walk runs each gate on the changed screens. The sources are Baymard, Apple HIG and NN/g. Gates A to F come from the muggle's findings and screenshots. `qa-sdet` runs G and H by script.

### Gate A: Capability and configuration mismatch

- An option that is disabled or has no resource behind it (dine-in with 0 tables) is hidden.
- A field that is enabled for this store but temporarily locked is grayed out with the reason beside it. A silent locked field is P1.

### Gate B: Smart context defaults and session memory

- Date, time, store, service and staff default to what the context implies (a closed day moves to the next open day).
- The last used store, view and choices survive reload, relaunch and back navigation. A one-time prompt never comes back.

### Gate C: Form validation torture test

- All missing fields are reported at once, inline beside their fields. No blocking Alert.
- Focus moves to the first invalid field and the view scrolls to it.
- Phone fields open the tel keyboard and amounts open the decimal keyboard.
- Error recovery round trip: fail, fix, submit, succeed. Turning off the option that caused the error also clears it, and the dialog closes cleanly.

### Gate D: Inline write-then-use round trip

- "Save & Immediately Use": a record created inline is selected and usable at once, without reload.
- Double-tap idempotency: tapping Save or Pay twice makes one row, one message and one charge.
- Sibling settings screens share one save model, never autosave on one and a Save button on the next.

### Gate E: 3 second shift glance and visual density (`ux-uat` reviews)

- Each working screen, Month View included, answers "what needs me now?" in 3 seconds, without scrolling on a phone.
- One primary CTA per viewport, sticky and floating bars included, and each does what its label says.
- Visual Restraint: at most one brand accent, muted semantic tones, calm hairline surfaces, no rainbow decoration.
- Sellable-screenshot test: the screenshot could go on a sales page as is. Anything you would crop is a defect.
- Check 390x844, iPad landscape and portrait, and Dark and Light.

### Gate F: Copy, raw keys and danger zone

- Copy is plain language a first-time `<country>` shop owner uses, matched to the active locale only (dates, weekdays and units included). No engineering jargon, no tone-deaf cheer on an empty store.
- Open every picker, toast and modal and look for raw keys (`store_type_sports_coach`) and placeholders (`%@`, `{{...}}`, `t('...')`). Each hit is P1. On a FULL walk, check every supported locale.
- Destructive actions sit in a separate danger zone, never beside everyday actions.

### Gate G: Cross-surface live sync (`qa-sdet`)

- Two actors in two sessions: the second sees the first's change through SSE or push without a manual refresh, and a value saved on Web admin shows at once on the consumer or mobile surface.
- Each outbound email and LINE message meets the channel contract: right recipient, no raw keys, no inline base64 images, links that resolve.
- Each camera-facing QR code passes QR Code Decode & Live Open (S1): `qa-sdet` decodes it again and confirms the origin and destination. Not decoded and opened is NOT RUN; a bare code, broken URL, wrong origin or 404 is P1 HOLD.

### Gate H: Dead ends and technical cleanliness (`qa-sdet`)

- Every screen has a way forward and back, and loading ends. No unintended escape to a WebView or external browser.
- Every paid, enabled or activated state has a reverse path. Every saved value survives a reload and a route revisit.
- 0 console errors, 0 responses with 4xx or 5xx, and no horizontal overflow. An error a test provokes on purpose is noted with its step.
- Touch targets are at least 44px (iOS and web) or 48dp (Android).
- Run the project's axe helper on web (keyboard and ARIA rules only, `color-contrast` off), the Apple Accessibility Audit on iOS and Compose accessibility checks on Android. Scan the accessibility tree for raw keys.

## Four trust checks (`ux-uat` and `sales-marketing`)

Every walk, DELTA included, runs all four. The muggle opens the screens and saves a full-resolution screenshot of each step. Reviewers read the walk's `manifest.tsv` first and open only the full-resolution PNGs (never downscaled) for the manifest rows matching their checks, then `qa-sdet` confirms against the store's settings and data. A project without the feature records N/A with the reason. A missing screenshot is NOT RUN.

| Check | Reviewer | The muggle does | PASS when |
| --- | --- | --- | --- |
| T1 Status and timeline honesty | `ux-uat` | Open the unpaid order as the customer and as staff. | Every status badge and progress timeline agrees with the store's rules and payment gates. With prepay on and payment unpaid, step 1 says awaiting payment, never preparing or in progress. |
| T2 Picker honesty | `ux-uat` | Open each table, room, staff and slot picker, pick an option and submit. | It lists only options that are free and valid for that time slot and assigned staff. No unavailable clutter, and no option that fails on submit. |
| T3 Overflow menu (`...`) fallback | `ux-uat` and `sales-marketing` | With no receipt printer, open `...` on an order and look for the receipt. | Essential actions stay reachable without the optional hardware, such as viewing the receipt or printing it through the system or browser. None is silently removed. |
| T4 Void and refund audit trail | `sales-marketing` and `ux-uat` | Cancel, void or remove an unpaid `QA-` order, refund a paid one, then open the daily close and the history. | The wording says void, cancel or refund, never "delete". The record keeps who and why. Void totals show in the daily close and history, so nobody can skim cash unseen. |

## Confirm and file (`qa-sdet`)

1. Confirm each finding (owner Decision 3A, 2026-12-28):
   - **Mandatory live device repeat for Walk `HOLD` defects:** anything that causes `HOLD` (confirmed confusion on a changed screen, stuck or lost on any screen, P0 or P1 defect, failed trust check, failed Skeptic Operator move, or failed rule 5 or 6 check) MUST be repeated live from its taps on the same device. Never replace live device repeat for a `HOLD` defect with PNG plus code. Run all required live repeats in one ordered pass per platform and store.
   - **Non-blocking warnings:** static visual, copy, density or wording findings that do not cause `HOLD` may be confirmed from the full-resolution PNG (never downscaled) plus code, without a live device repeat.
   - A finding you cannot repeat (or confirm, for warnings) goes back to the coordinator with what you saw.
2. Find the cause in code and grade it with the project's severity rubric.
3. Search open issues first, then file one issue per fix batch: exact screen and device, steps, screenshot paths, evidence, `Allowed files`, acceptance and a `ux-invariants` regression case. Label `ready-for-agent` when the correct result is clear and `ready-for-human` when the owner must choose.
4. **Targeted re-walk rounds:** after the fix lands, a `muggle` walks only the fixed flows plus the screen immediately before and after each fixed flow on the same device, unless a reason for a full re-walk is recorded on the issue.

## Verdict (`qa-sdet`)

Copy the muggle's screenshots and report to `blueDevil:~/projects/<project>/fileServer/sales/<YYYY-MM-DD>-<slug>/`, and never commit them. Post this report on the release issue, one per platform:

1. **Verdict line:** `UX-UI-WALK: PASS` or `UX-UI-WALK: HOLD`, then `mode: delta` or `mode: full`, `platform: web`, `ios`, `android` or `line`, and `sha: <sha>`.
2. **HOLD when:** any confirmed confusion on a changed screen; a confirmed stuck or lost finding on any screen; an open P0 or P1; or a gate, mission, trust check, Skeptic Operator move or rule 5 or 6 check that is NOT RUN. A failed trust check or Skeptic Operator move counts as confirmed confusion.
3. **Warnings:** every other confirmed finding, listed under the verdict and sent to Elon and the owner. Warnings never block.
4. **Gate Summary:** one row per gate, A to H, plus rule 5, each rule 6 step, moves S1 to S5 and trust checks T1 to T4: result, evidence, opened PNG paths.
5. **Journey Matrix:** one row per mission walked: result, taps, screens and PNG paths.
6. **Defects Filed:** issue number and severity.
7. **Four answers:** Q1 to Q4 in plain words, with every friction note, even on a PASS.
8. **Cleanup receipt:** each `QA-` record and how it was removed, and every simulator, emulator, browser or dev server shut down.

Retired names: `ui-walk-by-agent` and `ui-walk-mobile` are this skill now. A mobile walk is `platform: ios` or `platform: android` in the same verdict, never a separate token.
