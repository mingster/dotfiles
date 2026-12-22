# Quality gates for web projects

Read this before adding or changing lint rules, biome config, or eslint config in a web project bootstrapped with agent-team.sh, and before opening or verifying a PR that changes an interactive control or a validation error on any platform.

## Real UI proof (owner 2026-12-22)

A PR that adds or changes an interactive control (button, form, dialog, sheet, picker) proves it on the real rendered UI with XCUITest, Playwright or a Simulator tap. A unit test of a pure helper never counts, and neither does a test that mocks away the screen. Put this list in the PR body under `## Self-check`:

- [ ] `Buttons tapped:` each button or control by its exact label, the screen it is on, and the test or walk that tapped it.
- [ ] `Empty or invalid tap:` what the user saw after tapping submit with empty or invalid input. "Nothing happened" is a defect. When the control is disabled, show the visible reason.
- [ ] `Screenshots:` before and after each tap, attached to or committed under the PR.
- [ ] `Front door:` for a sign-in change or a walk, the lane that started signed out and used the real sign-in screen. Stubs and pre-seeded tokens do not count for this lane. Otherwise `n/a` with a reason.

## No Lying Errors (owner 2026-12-22)

- Each distinct failure cause has its own message that names the factual cause. Example: staff scheduled at another facility must not read as "outside business hours".
- Never stand in for a cause with a fake value, such as returning all closed hours for a facility mismatch.
- Each cause has a negative-path test that triggers it and checks its message.
- A sign-in failure may stay generic where naming the cause would reveal whether an account exists. Say so in the PR body.

`script/pr-review.sh` rejects a PR that breaks either gate with `Review: FAIL` and `Class: lazy-test`. That class follows the same path as `design`: the builder stops and reports, and a second such FAIL makes Redesign due.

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
