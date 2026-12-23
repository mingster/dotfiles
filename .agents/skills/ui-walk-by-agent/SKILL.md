---
name: ui-walk-by-agent
description: >-
  Retired name. The walk is ux-ui-walk now: a code-blind muggle walks, qa-sdet confirms
  and posts the verdict. Use ux-ui-walk for any walk of the live app.
---

# ui-walk-by-agent (retired, #2878)

This skill merged into `~/.agents/skills/ux-ui-walk/SKILL.md`. Run that one. This pointer stays until every project has synced, then the folder is deleted.

Where each part went:

| Old part | New home |
| --- | --- |
| Blind live walk, missions, form torture, screenshots | `ux-ui-walk`, walked by the `muggle` |
| Product-Eyes Visual Audit and Visual Restraint rubric | `ux-ui-walk`, Gate E, reviewed by `ux-uat` from the muggle's screenshots |
| Code phase, Day-0 store, form fuzzing, persistence, idempotency, reverse action | `ux-ui-walk`, Stage, Gates D and H, run by `qa-sdet` |
| Two-actor sync, channel contract, raw key scan, axe | `ux-ui-walk`, Gates F, G and H, run by `qa-sdet` |
| Spot, file, fix and re-verify | `ux-ui-walk`, Confirm and file |
| `ui-walk-mobile` and `UI-WALK-MOBILE: PASS` | `UX-UI-WALK: PASS` with `platform: ios` or `platform: android` |

Roles and release rules: `~/dotfiles/templates/agent-team/docs/agents/team.md`, Testing standard.
