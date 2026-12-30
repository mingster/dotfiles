---
name: write-spec
description: "Write spec.md for an accepted intent.md (Design stage of the AI-native SDLC): requirements and design for this codebase, conflicts with existing decisions, glossary terms and ADRs. Use when an intent is accepted, or the owner says \"write the spec\" or \"/write-spec\" for an intent folder."
---

# Write spec

The spec answers the intent: what exactly will be built in this codebase and why that way. It is committed next to its intent, and the pair is frozen once the spec is accepted. It records what was asked for and what was decided.

## Before writing

1. Read `docs/SDLC.md` if it exists; it overrides these defaults.
2. Read the intent. Its Status must include `Accepted`; if not, ask the owner to accept or edit it first (in an agent team, the owner approves once when the intent is Accepted, and the spec inherits that approval; agents make spec decisions with the recommended answer and list them under `Decisions` in the PR; `team.md`, Owner approval at intent).
3. Read `CONTEXT.md`, the ADRs that touch the area, the area's living design notes (`docs/<AREA>/_INDEX.md`) and the code paths involved. Find facts yourself.
4. Use the `grill-with-docs` skill for unresolved decisions and domain records: read `~/.agents/skills/grill-with-docs/SKILL.md` and follow it.

## spec.md template

```markdown
# <Intent title>: spec

Status: Proposed <YYYY-MM-DD> · Accepted <YYYY-MM-DD> (inherits intent)
Intent: [intent](intent.md)

## Summary
Two or three sentences: what changes for whom.

Deleted: the flag, step, layer or requirement this removes, or "nothing, because ...".

## Requirements
Numbered, testable statements in glossary terms. Each one says who can do what, what happens on failure, and who asked for it and why (a person, never "the ticket", "the reviewer", "the linter" or "the old code").

## User-facing copy
Every new or changed string a store, customer or staff member will read, as a table: i18n key, `tw`, `en`, `jp`, exact final wording (`en` and `jp` written natively, never translated from `tw`). In an agent team the copy is reviewed with the spec and the owner sees it in the look before production (`team.md`, Owner pauses); nobody asks him again at merge (owner rule 2026-10-23). Write "none" when the spec changes no user-facing text.

## Design
When the spec touches a shared module (wallet or ledger, notifications, auth or permissions, any lib others call), open with the caller's usage, then types and signatures, then the module map. Settle any open question that running code can answer with a throwaway spike in a scratch dir and paste the result here; only product trade-offs go to the owner.

How it fits the current code: data model changes, where the logic lives, screens and routes, jobs, integrations, permissions. Name real files and modules.

## Decisions and conflicts
Which ADRs this relies on, amends or supersedes (link new ADRs). Any place where two policies cannot both be satisfied, and who must decide.

## Owner steps
Each owner gated file this program edits (role files, `AGENTS.md`, team docs), one backticked path per line with what changes, for example "- `AGENTS.md`: add the new rule". Commits to these files carry `Owner-approved: intent <owner/repo>#<PR> accepted <date>`, and `ship.sh` refuses that trailer on a file not listed here. Hooks, `settings.json` and the approval tooling never go here: they keep the owner's own approval. Write "none" when the spec edits no gated file.

## Out of scope
What this spec deliberately leaves out.

## Risk checklist
One line each: tenancy, money, auth, data deletion. Security and cross-family review run on the first built slice, not on this spec.

## Test plan
The Functional tests that prove each requirement (owner rule 2026-10-21): numbered test cases, each naming the requirement it proves, the test file or command, and the observable result (command output, screenshot, DB row), never only "tests pass". Every requirement maps to at least one case. Each ticket later lists the cases it owns; passing them is the ticket's definition of done. Do not list Regression (the full suite) here: it runs only in the development pass before staging, or for a very large update with owner approval (in an agent team, the coordinator's approval recorded on the issue).

## Rollout
Migrations, backfills, flags, environments, anything the deploy needs.
```

## After writing

Use one of two `Status:` forms when the sibling `intent.md` is Accepted (for folders dated `2026-12-31` or later, `script/check-intent-roots.sh` rejects a bare `Status: Proposed <YYYY-MM-DD>`):

- `Status: Proposed <YYYY-MM-DD> · Accepted <YYYY-MM-DD> (inherits intent)` (or `Status: Accepted <YYYY-MM-DD>`) when no owner question remains. In an agent team, the spec inherits the intent's one owner approval through `Owner-approved: intent <owner/repo>#<PR> accepted <date>` on every commit that touches `spec.md` (citing the merged PR that added the Accepted sibling `intent.md` on that date), and its spec decisions are listed under `Decisions` in the PR (`team.md`, Owner approval at intent).
- `Status: Proposed <YYYY-MM-DD> (open: <question>)` when an unresolved owner question keeps the spec Proposed.

Show the draft, apply corrections, commit (`docs: spec <slug>`), then break it into issues (`to-tickets`); each ticket copies the Test plan cases and the User-facing copy rows it owns. If the plan changes during Build, record the change in the PR or a new ADR; do not edit the frozen pair.

## Writing rules

English, glossary terms from `CONTEXT.md`, no em dashes or spaced hyphens as punctuation.
