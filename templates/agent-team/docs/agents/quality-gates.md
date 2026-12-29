# Quality gates for web projects

Read before opening or verifying any PR that changes an interactive control, validation error, or QR code on any platform. Core verification discipline lives in `poteto-mode` (`principle-prove-it-works`, `principle-experience-first`, `principle-test-behavior-not-implementation`, `verify-this`, `control-ui`); this file holds our project delta.

## Owner mindset and four questions (owner 2026-12-22)

Prove the owner will NOT hit an obvious bug in the first 30 seconds on a real phone or iPad. Assume your first version has a glaring flaw and hunt it down before opening the PR.

Before finishing a UI change, validation change, or walk, answer in plain words:

1. **Q1 Real user from zero:** did I do what a real user does, with no stubs, no shortcuts and no pure helper substitutes?
2. **Q2 Honest reaction:** when I do the wrong thing (empty, invalid, conflicting), does the app visibly react AND tell the truth against what is on screen?
3. **Q3 Annoyance:** does anything feel annoying, slow, flickering or broken in the background, even if nothing crashed?
4. **Q4 Owner's 5 seconds:** if the owner opens this tomorrow, what is the FIRST thing that would piss them off?

Builders answer under `## Self-check` with evidence: the exact buttons tapped on the real rendered UI (XCUITest, Playwright or Simulator), what an empty or invalid tap showed, and screenshots (Q2 only for non-UI validation changes).

**No Lying Errors:** each failure cause has its own factual message and a negative-path test, never a generic catch-all or fake value (sign-in errors may stay generic where cause would leak account existence). `script/pr-review.sh` rejects helper-only UI proof and lying errors with `Review: FAIL` and `Class: lazy-test` (stop and report, as for `design`).

## Real QR Payload Proof

A camera-facing QR code must encode a valid absolute URL that opens the intended page.

- **Builder tests:** assert the exact absolute URL (origin and path); never mock the QR renderer to assert a bare code.
- **E2E and QA:** decode the rendered SVG or image unmocked and open the decoded URL live (no wrong origin, 404, empty path, or `localhost` on a deployed host). Undecoded = NOT RUN.
- **In-app scanner tokens:** bare tokens are allowed only when listed in the project's allowlist; still decode and match that entry.

## Pre-PR check script

Copy `bin/pre-pr-check.sh` into your project (runs <30s on changed files) and customize `project_web_root`, `project_web_js_check`, and `project_extra_checks` via `bin/pre-pr-check-hooks.sh` (see `bin/pre-pr-check.sh` for the hook interface and project Biome/ESLint configs). Optional alias: `git config alias.prepr "!bash bin/pre-pr-check.sh"`.
