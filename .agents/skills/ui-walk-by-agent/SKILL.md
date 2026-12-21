---
name: ui-walk-by-agent
description: >-
  Walk the app as a user across its required lanes, spot layout and flow defects,
  file one ready-for-agent issue per fix batch, open one PR for that batch, and
  re-verify on the same surface. Use when an agent must tap through live journeys.
---

# ui-walk-by-agent

Walk the product the way a customer or staff member does, on every required lane, then close each fix batch on the same surface.

## When to use this skill

Use `ui-walk-by-agent` for an autonomous walk. Navigate live flows, inspect console, network, layout, and copy. File one issue per fix batch, open one PR for that batch, and re-verify.

For a UX or UI walk, `ux-uat` (`role:ux`) runs `ux-ui-walk` (six merchant missions and eight gates); this skill holds the shared mechanics. `sales-marketing` never runs UI walks. Working files, mockups and screenshots save to `blueDevil:~/projects/<project>/fileServer/sales/`.

If the repo provides `docs/agents/ui-walk-facts.md`, read it before starting. It lists project-specific lanes, demo targets, native app steps, and cleanup rules that override the defaults in this skill.

## Safety and target boundaries

- Target only local dev or a designated staging/playground environment. Production stays out of the walk unless the project explicitly allows it.
- Leave maintenance or admin-only paths untouched unless the walk spec covers them.
- Use sandbox or test-mode payments only.
- Leave stored passwords and secret files unread.
- Use a named QA prefix for every test record you create (for example `QA-`).

## Two-Phase Blind Critique and Role Split

Reading source code before walking the product biases reviewers toward accepting what the implementation intended instead of seeing what a non-technical merchant or customer actually experiences. Separate blind critique from code inspection, and split functional state-machine checks from product-taste critique cleanly across roles.

### Two-phase blind workflow (screenshot and click first, code second)

1. **Phase 1 (Blind live walk and screenshot critique, NO repo code first):** Navigate the live app, tap through flows, and open every saved static and Layer 4 action-sequence PNG with an image viewing tool before reading repository source files, components, or PR diffs. Record every visual, copy, conversion, and UX defect strictly from what appears on screen.
2. **Phase 2 (Code inspection second):** Only after Phase 1 findings are written down, inspect repository code if needed to confirm root cause, separate copy defects from state-machine bugs, or list `Allowed files` on the filed issue.

### Role ownership (`qa-sdet`, `ux-uat`, `elon`)

In team release walks (including `ui-walk-mobile`), Elon dispatches both specialists in parallel or sequence so neither role dilutes the other (a solo walk covers all items):

- **`qa-sdet` (Day-1 functional and cross-surface walk):** owns Layer 1 Day-1 blank-store fresh entity journeys (0 items or services, 0 bookings, 0-cost and 0-rate defaults, onboarding link-return state survival, next-step CTA routing), Layer 2 interactive form fuzzing, locked-field visual/cursor/reason checks, round-trip toggle/disabled-button/error-recovery state machines (Owner-Defect Checks 1 and 2), unified save behavior across sibling settings (Layer 3), cross-surface Web-to-mobile live mutation parity (Owner-Defect Check 5), per-step console/network/overflow checks, raw i18n keys, accessibility, and capturing Layer 4 action-sequence screenshots.
- **`ux-uat` (`role:ux`, hands-on blind product taste and copy critique, `ux-ui-walk`):** drives the live surfaces itself, strictly in Phase 1 blind mode first (do NOT read repo code before walking screens and opening every PNG) on Claude Opus high. Owns the Product-Eyes Visual Audit, Visual Restraint rubric (Layer 3), non-tech small-business owner plain-language copy and tone (Owner-Defect Check 4), conversion clarity (single clear primary CTA per viewport, blank-slate copy, promise-to-product match), and danger-zone UX separation (Owner-Defect Check 3).
- **`elon` (Coordinator and shared taste bar):** holds each project's `docs/agents/owner-taste.md` (when present) as the shared CEO taste calibration bar when reviewing prototypes, interactive mockups, and specs, and dispatches both `qa-sdet` and `ux-uat` before releases.

## Per-step checks

At every interactive step (page load, modal open, form submit, tab switch, state transition), confirm all of the following.

1. Console errors. The browser console is clean and the page throws nothing.
2. Network errors. Browser responses include no 4xx or 5xx.
3. Horizontal overflow. `document.documentElement.scrollWidth <= window.innerWidth`.
4. Layout and controls. Primary controls are fully visible and buttons do not cover each other.
5. Flow integrity. Each step has a way forward or back, and loading ends.
6. Copy hygiene. Visible text matches the expected locale and no developer-facing or backend terminology leaks into user-facing copy.

Cleanup before finishing a lane:

- Note every created test record with its QA prefix and ID.
- Cancel, void, or delete every QA order, entry, or test row the walk created. Leave pre-existing rows in place.

## Product-Eyes Visual Audit (Mandatory Screenshot Review)

Look at the product the way someone choosing screenshots for a sales page would. On every key screen, save a PNG, open the file with an image viewing tool, and judge what you see. A DOM snapshot, a `scrollWidth` reading, or a saved but unopened file does not count.

Key screens are the first viewport of each walked page, the bottom of each form, and the primary staff and admin views. Scroll inner containers as well as the page.

Run all six checks on each key screen:

1. **Stray-locale and unit scan.** Every visible word belongs to the active locale. Look at date, month, and weekday headers (such as `December` or `Su Mo` in a non-English locale), duration and unit abbreviations (such as `1m` or `1h 5m`), third-party widget defaults, and wording that is translated but unnatural for the region.
2. **Full-viewport CTA conflict.** Across the whole visible viewport, sticky and floating bars included, only one primary call to action competes for the tap. Each CTA does what its label suggests (for example, it never scrolls the user backward).
3. **Above-the-fold priority.** On a mobile viewport, the user's main focus (today's date, queue position, pickup time, primary action) is visible without scrolling. Disabled past items, stale data, or duplicate estimates do not push it out of view, inside inner scroll containers too.
4. **Role job-to-be-done and flow friction.** Name the active persona (for example customer, counter, kitchen, admin) and the decision they make here. Every fact that decision needs is on screen, and no step is redundant.
5. **Sellable-screenshot test.** The live screenshot could go on the marketing page as is. Anything you would crop or hide is a defect.
6. **Settings-to-behavior and promise-to-product.** Customer-facing behavior matches what the settings copy says and what the public marketing pages promise.
7. **Visual Restraint rubric (owner taste bar).** At most one primary brand accent color appears on screen, semantic tones stay muted, surfaces stay calm with hairline borders, and decorative rainbow accents are absent.

The audit is complete when the walk report lists, for every key screen, the locale, the viewport, the path of the opened PNG, and a pass or a defect for each of the seven checks.

## Four-Layer Interactive Walk (Mandatory)

Static screenshots of pre-seeded demo data miss onboarding friction, broken inputs, silent locked fields, inconsistent save patterns, and visual clutter. Team walks split the four layers and five owner-defect checks cleanly between `qa-sdet` (functional and cross-surface state machines) and `ux-uat` (hands-on blind taste, copy, conversion, and danger-zone critique) per `## Two-Phase Blind Critique and Role Split`; a solo walk runs all of them in addition to per-step checks and the Product-Eyes visual audit.

### Layer 1: Day-Zero Fresh Store or Entity Journey (`qa-sdet`, copy critiqued blind by `ux-uat`)

Never rely solely on pre-seeded demo data or existing demo stores.

1. Create a fresh store or entity from scratch (with a QA prefix) and complete the onboarding wizard end to end.
2. Tap external or preview links during setup, then switch back to the app or tab and confirm wizard and form state survive intact.
3. Inspect initial setup progress, smart pre-filled defaults, and the genuine zero-data state (Check 1 below) so a new merchant or user does not face an empty trap, misleading defaults, or tone-deaf copy.
4. Tap every next-step CTA on the post-onboarding screen and confirm each routes to the promised in-app step. Flag any unexpected WebView or browser escape or blank-slate friction as P1.
5. Delete or void every QA entity created during this layer during lane cleanup.

### Layer 2: Interactive Form Fuzzing and Locked-Field Reason (`qa-sdet`)

On every modal, sheet, and settings form walked, interact with every visible control instead of reading the form passively.

1. Clear and type new values into editable text and numeric inputs, run the round-trip toggle and error-recovery check (Check 2 below), submit or save, and reload the screen to confirm every change persists.
2. Inspect every `disabled` or `readOnly` field and confirm all three requirements hold: unmistakable grayed-out visual styling, a disabled pointer cursor (`cursor-not-allowed` on web, or clear native disabled appearance on mobile), and an inline explanation stating why the field is locked.
3. Grade any silent non-editable field (missing visual cue, missing disabled cursor on web, or missing inline lock reason) as an immediate P1 defect.

### Layer 3: Cross-Screen Consistency (`qa-sdet`) and Visual Restraint Rubric (`ux-uat`)

1. **Unified save model across sibling settings (`qa-sdet`).** Walk sibling settings screens and confirm they use one consistent save model (never mix autosave on one sibling settings screen with an explicit Save button on another). Flag a mixed save model as a defect.
2. **Visual Restraint taste rubric (`ux-uat`, calibrated against `docs/agents/owner-taste.md` when present).** Judge every walked screen and mockup blind against four restraint checks: at most one primary brand accent color, muted semantic tones for badges and status states, calm hairline surfaces without heavy boxes, and zero rainbow or multi-color decorative accents.

### Layer 4: Action-Sequence Screenshots (captured by `ux-uat` and `qa-sdet`)

Static screen captures alone do not prove interactive transitions. Attach an action sequence alongside static captures for each interactive journey walked. `ux-uat` drives the journey and captures its own sequence, then runs Phase 1 blind critique without touching repo code. `qa-sdet` captures are extra evidence, never a substitute:

1. **Before-tap:** the initial state before triggering the action, external link, or edit.
2. **After-tap:** the immediate transition, modal, sheet, or preview destination.
3. **After-app-return:** the screen immediately after returning from an external link, browser tab, or switched app, proving state survived.
4. **After-edit:** the screen after clearing and typing into inputs, toggling switches, saving, and reloading, proving persistence and locked-field reasons.

Open every PNG in the sequence with an image viewing tool and list each screenshot path in the walk report.

## Five Mandatory Owner-Defect Checks

Across `qa-sdet` and `ux-uat`, every release walk actively runs all five checks below (each labeled with its owning role). Record a pass or defect for each check in the walk report and grade any failure as P1 unless the project rubric classifies it higher.

1. **Blank and zero-state new-account journey (`qa-sdet` functional flow; `ux-uat` blind copy and conversion critique).** Never walk only pre-seeded demo data. Walk a brand-new account or store in its genuine zero-data state (0 items or services, 0 bookings, 0-cost and 0-rate defaults) to catch zero-state traps, misleading default states, broken empty layouts, and tone-deaf empty copy.
2. **Round-trip toggle, disabled-button, and error-recovery state machine (`qa-sdet`).** On every switch, form, and dialog, test the failure-and-revert path: turn a toggle ON, trigger a validation error, turn it OFF, and confirm the dialog or sheet closes cleanly without trapping the user. Confirm every disabled button or input is visibly grayed out with `cursor-not-allowed` on web (or clear native disabled styling on mobile), and confirm downstream step buttons stay disabled until prerequisite steps succeed.
3. **Destructive-action and danger-zone separation (`ux-uat`, blind UX critique).** Inspect every menu, settings screen, and form for destructive actions. Flag any destructive red item placed adjacent to an everyday action (such as Delete Account stacked right under Sign Out) and any delete button wedged between a toggle and its helper text. Destructive actions belong in a clearly separated danger zone.
4. **Non-tech small-business owner plain-language and tone (`ux-uat`, blind copy critique).** Read every visible heading, button, empty state, and dialog as a non-technical small-business owner. Flag engineering or permission jargon, vague primary CTAs (such as a bare Continue button that hides the main share or QR path), and tone-deaf celebratory copy on zero-business screens.
5. **Cross-surface live mutation parity (`qa-sdet`).** After saving a price, setting, or assistant mutation on one surface (such as web admin or an assistant drawer), verify the updated value immediately appears on the consumer or mobile surface without stale cache or manual page reload.

## Multi-locale Visual & Layout Pass

Read the supported locales and the primary locale from `docs/agents/ui-walk-facts.md` when the repo has it. If it is missing or lists no locales, take them from the app's locale configuration and name that source in the walk report.

| Walk | Primary locale | Secondary locales |
| --- | --- | --- |
| Diff-scoped staging walk | Full Product-Eyes audit on the key screens in scope | When the diff touches copy, dates or times, calendars, units, or third-party widgets: spot-check every secondary locale on each affected screen |
| Full sweep (weekly or pre-release) | Full Product-Eyes audit on every core customer and admin screen | The same full audit, in every supported locale |

A spot-check opens a mobile-width screenshot and confirms two things:

- **Locale purity.** Check 1 of the Product-Eyes audit passes.
- **Text expansion and wrapping.** Longer translations do not clip, overlap, truncate key information, or push a primary control out of view.

## Raw i18n Key and Placeholder Check (Mandatory)

Run this on every lane (Web, iOS, Android, LIFF) and in every locale the walk covers. It applies to every screen, sheet, modal, picker, toast, and the accessibility tree (VoiceOver and TalkBack labels, `aria-label`), not only to the default view of a page.

1. **Open what is hidden.** Open every picker, menu, segmented control, modal, and create or edit flow on the screen. A passive default view does not count: raw keys hide most often in picker options and type lists (such as `store_type_sports_coach`).
2. **Scan for raw keys.** Any visible label or accessibility label that is an untranslated localization key is a defect. Look for known prefixes (`store_type_*`, `mobile_*`, `store_settings_*`, `rsvp_*`, `plan_name_*`) and for any snake_case token matching `^[a-z][a-z0-9]*(_[a-z0-9]+)+$`.
3. **Scan for raw placeholders.** Any visible `%@`, `%d`, `%s`, `{{...}}`, `{0}`, or `t('...')` is a defect.
4. **Check every picker option.** Each option in each opened picker shows localized copy in the active locale.
5. **Grade.** Each hit is an immediate P1 defect. Record the screen, the locale, the exact raw text, and the screenshot path in the walk report.

The check is complete when the walk report lists, for every screen and opened picker or modal, the locale and a pass or the raw strings found. On iOS, `bash ~/dotfiles/script/check-ios-ui-standards.sh` also flags `LocalizedStringKey("...\(x)")` (rule `swift_interpolated_localized_key`), a common source of raw keys; the lint does not replace the walk.

## Repeat, Revisit, Two-Actor, and Channel Checks

After every interactive flow, run this checklist before filing or closing an issue.

1. **Two-Actor loop.** For any flow where one actor's action updates a shared record or sends a message to another actor, use two separate browser sessions or incognito contexts. In session 1, Actor A performs the action (places an order, sends a message, or updates a record). Switch to session 2 and confirm that Actor B sees the updated state without a manual refresh. Return to session 1 and verify that Actor A's view reflects Actor B's response or acknowledgment.
2. **State persistence and one-time prompt check.** After any form save, mutation, or toggle, reload the page fully and then revisit the same route. The saved value or state must persist across both the reload and the route revisit. Separately, verify that any one-time prompt (such as a first-run dialog or a country confirmation) does not reappear after a page reload or a back-and-forward navigation.
3. **Repeat-save idempotency check.** Submit the same form or tap the same save button twice in a row. The second save must not create duplicate rows, duplicate notification messages, or duplicate charges. Count rows before and after each save.
4. **Reverse-action check.** Any paid, enabled, or activated state must expose a matching cancel, disable, or deactivate path without hidden steps. Tap through the full reverse flow and confirm the state reverts.
5. **Keyboard and ARIA accessibility check.** Verify no two buttons on the same card or panel fire the same action. Run `assertNoCriticalA11yViolations` from your project's axe helper (see below) on every staff-facing or interactive page. The helper uses `@axe-core/playwright` with keyboard and ARIA rules only, excluding `color-contrast` and `color-contrast-enhanced`.
6. **External channel and email contract check.** After any action that triggers an outbound email, push notification, or messaging channel message, open the delivered payload or the sent-items log and confirm that: (a) no raw i18n key placeholders appear in the subject or body (such as `t('some.key')` or `{{key_name}}`), (b) no raw inline base64 image data appears in the body (`src="data:image/`), (c) every link in the body resolves to a reachable URL in the target environment, and (d) the recipient address or push token and the subject or headline match the expected user and triggered event.

## Accessibility check with @axe-core/playwright

Scope the axe scan to keyboard-accessible and ARIA rule IDs only. Do not use broad WCAG tag scans, which produce high false-positive rates from color-contrast and landmark heuristics on custom designs.

Recommended rule set (TypeScript, adapt to your project's helper path):

```typescript
import { AxeBuilder } from "@axe-core/playwright";
import { expect } from "@playwright/test";
import type { Page } from "@playwright/test";

const INTERACTIVE_RULE_IDS = new Set<string>([
  "aria-required-attr",
  "aria-required-children",
  "aria-required-parent",
  "aria-roles",
  "aria-valid-attr",
  "aria-valid-attr-value",
  "button-name",
  "input-button-name",
  "nested-interactive",
  "label",
  "scrollable-region-focusable",
  "frame-title",
  "select-name",
  // image-alt is excluded: content rule, not a keyboard/ARIA rule, noisy on decorative images.
]);

export function filterBlockingA11yViolations<
  T extends { id: string; impact: string | null | undefined },
>(violations: T[]): T[] {
  return violations.filter(
    (v) => v.impact === "critical" || INTERACTIVE_RULE_IDS.has(v.id),
  );
}

export async function assertNoCriticalA11yViolations(page: Page): Promise<void> {
  const results = await new AxeBuilder({ page })
    .withRules([...INTERACTIVE_RULE_IDS])
    .disableRules(["color-contrast", "color-contrast-enhanced"])
    .analyze();

  const violations = filterBlockingA11yViolations(results.violations);

  expect(
    violations,
    `Critical/interactive a11y violations on ${page.url()}:\n${violations
      .map((v) => `[${v.impact ?? "?"}] ${v.id}: ${(v as { description?: string }).description ?? ""}`)
      .join("\n")}`,
  ).toHaveLength(0);
}
```

Key design decisions:

- `withRules()` scopes the scan to the explicit rule list, avoiding unrelated noisy rules.
- `color-contrast` and `color-contrast-enhanced` are explicitly disabled (high false-positive rate on custom palettes).
- `filterBlockingA11yViolations` is exported as a pure function so it can be unit-tested without a live browser.
- `image-alt` is excluded from INTERACTIVE_RULE_IDS: it is a content rule, not a keyboard/ARIA interactivity rule, and produces noise on decorative images.

## Spot, file, fix, and re-verify

Repeat until every defect in scope is closed or explicitly deferred.

1. **Spot.** Save full-resolution static and Layer 4 action-sequence screenshots (before-tap, after-tap, after-app-return, and after-edit), the exact URL or screen, the viewport or device, the console or network evidence, and the shortest repro. Attach the action-sequence screenshots alongside static captures in the walk report.
2. **Grade.** Use the project's severity rubric. P0 or P1 blocks release. P2 is fixed before go-live. P3 waits on the polish backlog.
3. **Deduplicate and file one issue per fix batch.** Search open issues first. Comment fresh evidence on an existing issue that already covers the defect. Otherwise group defects that one code change can close, file one issue per batch, and label it:
   - `ready-for-agent`: the correct result is clear. This covers concrete UX, copy, locale, layout, duplicate-CTA, and missing-field defects.
   - `ready-for-human`: the owner must choose. This covers product policy, pricing, production, and workflow-step trade-offs (for example, removing or reordering a step). State the options and file it apart from the clear fixes, so they do not wait on it.

   Each issue contains: exact URL and viewport, step-by-step reproduction, screenshot path, console/network/DOM evidence, Allowed files, and Acceptance criteria.
4. **Fix.** Dispatch the developer role on that issue. One pull request closes the batch.
5. **Re-verify.** After the fix is on the target, walk the same flow on the same viewport or device. The original defect is gone, the per-step checks still pass, and QA rows from the re-check are removed.
