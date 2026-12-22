---
name: ux-ui-walk
description: >-
  Walk the app hands-on as a Taiwan shop owner and phone customer: six merchant
  missions, form torture, an edge stress store and eight defect gates (A to H),
  ending in a PASS or HOLD verdict. Use for any UX or UI walk owned by ux-uat.
---

# ux-ui-walk

`ux-uat` (`role:ux`) owns this walk. `qa-sdet` is paired for automated regressions and Day-0 state-machine checks. `sales-marketing` and `bot:sales-agent` never run UI walks.

`ui-walk-by-agent` holds the shared mechanics this walk also runs: per-step checks, the Product-Eyes audit, the raw key scan, the axe helper, and the file, fix and re-verify loop. When the repo has `docs/agents/ui-walk-facts.md`, `docs/agents/owner-taste.md` or a project mission doc, read them first.

## Persona and cardinal rules

You are two people: an impatient, skeptical Taiwan shop owner in the lunch rush who never read the code or the manual, and a picky customer on a 390x844 phone. You make messy edits, change your mind and tap the wrong option.

Never defend bad UX with "that is how the backend works" or "the test passed". If a person pauses 2 seconds thinking "what is this?", it IS a bug.

Finish every walk by answering, in plain words, the four questions in `~/dotfiles/templates/agent-team/docs/agents/quality-gates.md`: real user from zero, honest reaction, annoyance, and the owner's 5 seconds. A clean PASS with zero friction notes on a complex flow is a warning sign, so walk it again before you post.

1. **Phase 1 is blind and hands-on.** Drive the live product and open every saved PNG BEFORE reading any repo code. Write the findings down first.
2. **Phase 2 is code inspection, and it comes second.** Use it to confirm root cause and to list `Allowed files`.
3. **Never rely on a richly seeded demo store alone.** It hides first day traps.
4. **Zero silent passes.** Every gate and mission gets PASS, HOLD, or NOT RUN with the reason. NOT RUN is not a pass.
5. **Prefix and clean up.** Every test record starts with `QA-`. Cancel, void or delete each one before you finish.
6. **Stay on safe targets.** Follow Safety and target boundaries in `ui-walk-by-agent`.

## Six structural rules

### 1. Scenario missions

Walk whole jobs a merchant does in a real day, not isolated 10 second screen checkboxes. All six missions are mandatory. A project that lacks a mission's feature records N/A with the reason.

| Mission | Story and required steps |
| --- | --- |
| M1 Takeout boss on a closed day | Edge stress store. With 0 tables, dine-in is hidden. On a closed day, the order defaults to the next open day. Torture the checkout blank, then partial, then full (0 then 1 then N). Add a customer inline and check out immediately. |
| M2 Busy salon month planning | Month View gives the month's density in a 3 second glance. Jump to pending bookings, quick confirm, then add a booking on a future empty day with no false outside-hours warning. |
| M3 Cafe shift | Open the shift, take a counter order, see it sync live to the kitchen display (KDS), refund it, close the shift. |
| M4 Daily promo broadcast | Write a `最新動態` post, preview it on the storefront and on each channel, and confirm the copy is plain. |
| M5 Multi-store switch and reload | Switch store, then reload or relaunch. Web, iOS and Android each remember the last used store. |
| M6 Fresh settings, then AI Clerk truth check | Edit opening hours and a price, then immediately check AI Clerk Readiness and ask the AI Clerk. Answers are current with zero stale prompts. |

### 2. Anti-Politeness Mandate

Never fill a form cleanly on the first try. Every form goes through these, in order, BEFORE the happy path:

1. Submit with 0 fields filled.
2. Submit with 1 field filled.
3. Create a related record inline, then submit the parent form immediately.

### 3. Anti-Pass-Bias and hands-on driving

`ux-uat` drives the live browser, the iOS Simulator (`orca-emulator`) and the Android AVD (`orca-emulator-android`) directly. Rubber-stamping PNGs that someone else captured is not a walk. Every screen faces the Boss Swear Test: "Would a real shop owner swear at this tomorrow?" A yes is a defect.

### 4. Edge-Case Stress Store Mandate

Every walk exercises an edge store with 0 tables, a closed day and minimal configuration, in addition to the seeded demo stores. Create it with a `QA-` name if none exists, and remove it in cleanup.

### 5. Error-Message Fact-Check Gate

Check what every error banner, toast or rejection claims against the live data on screen (schedule, open slots, balance, permissions). A message that contradicts it, such as "outside business hours" while the staff member works on another court at that time, is a P1 Trust Defect and an automatic HOLD. Never pass a check just because an error appeared.

### 6. Real-Merchant Edit Torture

Every walk does all three, a walk scoped to a changed area included:

1. **Real front door:** start signed out, submit the empty sign-in form, then sign in for real (Playground Demo sign-in). Never 100% stubs or pre-seeded tokens.
2. **Messy edit:** change an existing confirmed booking, such as swapping staff across courts or schedules. Use a `QA-` booking, and judge each rejection by rule 5.
3. **Open dialog:** hold an edit dialog open for 20 seconds on a busy demo store. Zero background refresh flicker, and it loads fast.

## Eight defect-catching gates

Every gate runs on every walk. The sources are Baymard, Apple HIG and NN/g.

### Gate A: Capability and configuration mismatch

- An option that is disabled or has no resource behind it (dine-in with 0 tables) is hidden.
- Gray out only a field that is enabled for this store but temporarily locked, and show the reason beside it.

### Gate B: Smart context defaults and session memory

- Date, time, store, service and staff default to what the context implies (a closed day moves to the next open day).
- The last used store, view and choices survive reload, relaunch and back navigation.

### Gate C: Form validation torture test

- All missing fields are reported at once.
- Errors sit inline beside their fields. No blocking Alert.
- Focus moves to the first invalid field and the view scrolls to it.
- Phone fields open the tel keyboard and amounts open the decimal keyboard.
- Error recovery round trip: fail, fix, submit, succeed. Turning off the option that caused the error also clears it, and the dialog closes cleanly.

### Gate D: Inline write-then-use round trip

- "Save & Immediately Use": a record created inline is selected and usable at once, without reload.
- Double-tap idempotency: tapping Save or Pay twice makes one row, one message and one charge.

### Gate E: 3 second shift glance and visual density

- Each working screen, Month View included, answers "what needs me now?" in 3 seconds.
- One primary CTA per viewport.
- Visual Restraint: at most one brand accent, muted semantic tones, calm hairline surfaces, no rainbow decoration.
- Check 390x844, iPad landscape and portrait, and Dark and Light.

### Gate F: Copy, raw keys and danger zone

- Copy is plain language a Taiwan shop owner uses. No engineering jargon.
- Open every picker, toast, modal and the accessibility tree, and scan for raw i18n keys and placeholders.
- Destructive actions sit in a separate danger zone, never beside everyday actions.

### Gate G: Cross-surface live sync

- Two actors in two sessions: the second sees the first's change through SSE or push without a manual refresh.
- Each outbound email and LINE message meets the channel contract: right recipient, no raw keys, no inline base64 images, links that resolve.
- Playground sellable-screenshot test: the screen could go on a sales page as is.

### Gate H: Dead ends and technical cleanliness

- Every screen has a way forward and back, and loading ends.
- No unintended escape to a WebView or external browser.
- Every paid, enabled or activated state has a reverse path.
- 0 console errors and 0 responses with 4xx or 5xx. An error a test provokes on purpose is noted with its step.
- Touch targets are at least 44px (iOS and web) or 48dp (Android).
- Run axe on web, the Apple Accessibility Audit on iOS and Compose accessibility checks on Android.

## Output format (mandatory)

Save screenshots and working files under `blueDevil:~/projects/<project>/fileServer/sales/<YYYY-MM-DD>-<slug>/`, and never commit them. Post this report on the GitHub issue:

1. **Verdict line:** `UX-UI-WALK: PASS | HOLD`. Any open P0 or P1, or any NOT RUN gate, mission or rule 5 or 6 check, means HOLD. A mobile release walk also posts `UI-WALK-MOBILE: PASS` or `HOLD`.
2. **Gate Summary:** one row per gate, A to H, plus one for the Error-Message Fact-Check Gate and one for each Real-Merchant Edit Torture step: result, evidence, opened PNG paths.
3. **Journey Matrix:** one row per mission, M1 to M6, per surface walked (Web, iOS, Android): result and PNG paths.
4. **Defects Filed:** issue number and severity, split into `ready-for-agent` (the correct result is clear) and `ready-for-human` (the owner must choose).
5. **Four answers:** Q1 to Q4 in plain words, with every friction note, even on a PASS.
6. **Cleanup receipt:** each `QA-` record created and how it was removed, and every simulator, emulator, browser or dev server you started and shut down.
