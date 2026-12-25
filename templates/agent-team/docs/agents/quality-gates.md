# Quality gates for web projects

Read this before adding or changing lint rules, biome config, or eslint config in a web project bootstrapped with agent-team.sh, and before opening or verifying a PR that changes an interactive control, a validation error or a QR code on any platform.

## Owner mindset and four questions (owner 2026-12-22)

Your job is not to make tests green or tick boxes. Prove the owner will NOT hit an obvious bug in the first 30 seconds on a real phone or iPad. Assume your first version has a glaring flaw a 5 second user would hit, and hunt it down before the PR opens.

Before you finish a UI change, a validation change or a walk, answer these honestly in plain words:

1. **Q1 Real user from zero:** did I do what a real user does, with no stubs, no shortcuts and no pure helper substitutes?
2. **Q2 Honest reaction:** when I do the wrong thing (empty, invalid, conflicting), does the app visibly react AND tell the truth against what is on screen?
3. **Q3 Annoyance:** does anything feel annoying, slow, flickering or broken in the background, even if nothing crashed?
4. **Q4 Owner's 5 seconds:** if the owner opens this tomorrow, what is the FIRST thing that would piss them off?

A builder answers under `## Self-check` with evidence: the exact buttons tapped on the real rendered UI (XCUITest, Playwright or Simulator), what an empty or invalid tap showed, and screenshots. For a validation change with no UI, answer Q2.

**No Lying Errors:** each failure cause has its own factual message and a negative-path test. Never a generic catch-all or a fake value, such as all closed hours for a facility mismatch. A sign-in error may stay generic where the cause would reveal whether an account exists.

`script/pr-review.sh` rejects helper-only or mocked-out UI proof, and lying errors, with `Review: FAIL` and `Class: lazy-test`. The builder then stops and reports, as for `design`.

## Real QR Payload Proof

A camera-facing QR code is one a phone or tablet camera scans. It must hold an absolute URL that opens the intended page.

- **Builder tests:** assert the exact payload is a valid absolute URL with the intended origin and path. Never mock the QR renderer to assert a bare code or short string.
- **E2E and QA:** on every screen that shows a QR code, decode the rendered SVG or image with no mock, then open the decoded URL live. It must land on the intended page: no wrong origin, no 404, no empty path, no `localhost` on a deployed host. Not decoded and opened is NOT RUN, never PASS.
- **In-app scanner tokens:** a bare token is allowed only when the app's own scanner reads it and the project's allowlist names it. Still decode it and match it to that entry. Every other QR counts as camera-facing.

## Pre-PR check script

`bin/pre-pr-check.sh` in this template is a project-agnostic local gate that runs in under 30 seconds on changed files only. Copy it to `bin/pre-pr-check.sh` in your project and implement the three hook functions to match your layout:

| Hook | What to do |
|---|---|
| `project_web_root` | Print the absolute path to the directory where your web linter runs. Leave empty to skip the web lint step. Set to `${REPO_ROOT}` for a web app that lives at the repository root. |
| `project_web_js_check` | Run biome on all changed web files and eslint only on JS/TS files. The default calls `bunx biome` then `bunx eslint`. Override this hook when your project uses npm or pnpm instead of Bun. |
| `project_extra_checks` | Add project-specific gates such as prisma-in-loop, locale consistency, or contract tests. |

Override hooks without editing the script by creating `bin/pre-pr-check-hooks.sh` in your project. That file is sourced automatically if it exists. See `bin/pre-pr-check.sh` for the full hook interface.

Add a Git alias so the check is easy to invoke:

```sh
git config alias.prepr "!bash bin/pre-pr-check.sh"
```

## Biome 2.1+ recommended a11y and security rules

These eight rules catch the highest-value accessibility and security issues with minimal noise. Add them to `biome.json` under `linter.rules`.

For Biome 2.5 and later, use `"preset": "none"` to disable the recommended set before enabling individual rules:

```json
{
  "linter": {
    "rules": {
      "preset": "none",
      "a11y": {
        "useKeyWithClickEvents":   "error",
        "noStaticElementInteractions": "error",
        "useSemanticElements":     "warn",
        "useButtonType":           "error",
        "useValidAnchor":          "error"
      },
      "security": {
        "noDangerouslySetInnerHtml": "error"
      },
      "nursery": {
        "noMisusedPromises":  "error",
        "noFloatingPromises": "warn"
      }
    }
  }
}
```

For Biome 2.1 to 2.4, replace `"preset": "none"` with `"recommended": false` (the `preset` key was added in 2.5):

```json
{
  "linter": {
    "rules": {
      "recommended": false,
      "a11y": { ... },
      "security": { ... },
      "nursery": { ... }
    }
  }
}
```

Rule rationale:

- `useKeyWithClickEvents` / `noStaticElementInteractions`: non-interactive elements with `onClick` are unreachable by keyboard.
- `useSemanticElements`: prefer `<button>` over `<div role="button">`.
- `useButtonType`: a `<button>` without `type` defaults to `submit`, which breaks unrelated forms.
- `useValidAnchor`: anchors without a valid `href` break navigation.
- `noDangerouslySetInnerHtml`: XSS vector; nearly always has a safe alternative.
- `noMisusedPromises` / `noFloatingPromises` (added in Biome 2.1): unhandled rejections cause silent failures and hard-to-debug state.

Enable VCS integration so biome respects `.gitignore` without a separate exclusion list:

```json
{
  "vcs": {
    "enabled": true,
    "clientKind": "git",
    "useIgnoreFile": true
  }
}
```

## ESLint no-restricted-imports layer boundary pattern

Prevents lower-level modules from importing higher-level ones (the classic "lib should not call actions" rule). Add a config block per boundary in `eslint.config.mjs`:

```js
{
  // lib/ must not depend on the actions layer.
  files: ["src/lib/**/*.{ts,tsx,js,jsx}"],
  ignores: ["**/__tests__/**", "**/*.test.*"],
  rules: {
    "no-restricted-imports": [
      "error",
      {
        patterns: [
          {
            group: ["@/actions", "@/actions/*"],
            message:
              "src/lib/ files must not import from actions. Move shared logic into lib, or call the action from the component layer.",
          },
          {
            group: ["**/actions", "**/actions/*"],
            message:
              "src/lib/ files must not import from actions. Move shared logic into lib, or call the action from the component layer.",
          },
        ],
      },
    ],
  },
},
```

Add one block per boundary you want to enforce. The `ignores` clause keeps test files out of scope so test helpers can import freely.

Common boundaries for a Next.js app-router project:

| Layer that must not import | Restricted group |
|---|---|
| `src/lib/` | `@/actions`, `**/actions/*` |
| `src/lib/` | `@/components`, `**/components/*` |
| `src/server/` | `@/app`, `**/app/*` |

Adjust the alias prefixes (`@/`) to match your `tsconfig.json` paths.
