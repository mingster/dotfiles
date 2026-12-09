# Quality gates for web projects

Read this before adding or changing lint rules, biome config, or eslint config in a web project bootstrapped with agent-team.sh.

## Pre-PR check script

`bin/pre-pr-check.sh` in this template is a project-agnostic local gate that runs in under 30 seconds on changed files only. Copy it to `bin/pre-pr-check.sh` in your project and implement the three hook functions to match your layout:

| Hook | What to do |
|---|---|
| `project_web_root` | Print the absolute path to the directory where your web linter runs. Leave empty to skip the web lint step. |
| `project_web_js_check` | Run biome and eslint (or any linter) on the JS/TS files passed as arguments. The default implementation calls `bunx biome` then `bunx eslint`. |
| `project_extra_checks` | Add project-specific gates such as prisma-in-loop, locale consistency, or contract tests. |

Add a Git alias so the check is easy to invoke:

```sh
git config alias.prepr "!bash bin/pre-pr-check.sh"
```

## Biome 2.x recommended a11y and security rules

These eight rules catch the highest-value accessibility and security issues with minimal noise. Add them to `biome.json` under `linter.rules`:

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

Rule rationale:

- `useKeyWithClickEvents` / `noStaticElementInteractions`: non-interactive elements with `onClick` are unreachable by keyboard.
- `useSemanticElements`: prefer `<button>` over `<div role="button">`.
- `useButtonType`: a `<button>` without `type` defaults to `submit`, which breaks unrelated forms.
- `useValidAnchor`: anchors without a valid `href` break navigation.
- `noDangerouslySetInnerHtml`: XSS vector; nearly always has a safe alternative.
- `noMisusedPromises` / `noFloatingPromises`: unhandled rejections cause silent failures and hard-to-debug state.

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
