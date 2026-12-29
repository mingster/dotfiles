# Engineering integration

Read before judging reviews, tests, or merges. Shipping, carry rules, and baseline bugs follow `.agents/skills/poteto-mode/worker.md`, `.agents/skills/poteto-mode/playbooks/shipping.md`, and `.agents/skills/poteto-mode/playbooks/autopilot-full.md`; this file holds our Orca and `ship.sh` delta.

## Review and tests

- **Extra Strong review:** only money transactions or explicit request (`team.md`). PR bodies state QA Verdict and `Extra Strong review: required (<reason>)` or `skipped (outside owner rule)`.
- **Cold review vs QA Verdict:** `~/dotfiles/script/pr-review.sh` runs in CI after Checks pass. `ship.sh` merges code PRs only on cross-family non-author `Verdict: PASS` (cold `Review: FAIL` blocks; markdown + `changelog.d/` only PRs land on cold `Review: PASS`). `qa-sdet` runs parent vs head (`qa-sdet-execution.md`). Never start QA on red Checks; coordinator never posts `Verdict:` or `Review:`.
- **Test only the change:** builders run unit `Tests:`, edited-file lint, and typecheck (`~/dotfiles/script/head-checks.sh` owns scoped tests and `web/src/__tests__/`). Full Regression runs only pre-staging or with recorded coordinator approval. Iterating: `ONLY=<cases>`, then `JOBS=<n>`.
- **Checks and intent roots:** compare red checks to clean `origin/main`; load errors (0 tests run) fail. Verifier confirms every tracked `docs/intent/<dir>/spec.md` or `tickets.md` has a tracked sibling `intent.md`. New per-PR checks stay under 60 s.
- **Hooks, exemptions, verifier briefs:** Claude Bash PreToolUse guards `.env.local` leaks (`python3 -m unittest discover -s .claude/hooks/tests`); hook/settings merge per `team.md`, Role changes. Exemptions need receipt proof. Verifier briefs pass `--command` to `post-verdict.sh`, verify distinct dispatch IDs (`worker-show`), delete superseded malformed Verdicts, confirm dependency PRs are MERGED, and use unique browser `--session`.

## Merge rules

- Merge trunk in; never rebase, force push, or `--admin`. Pre-existing `origin/main` failures get their own issue, never block unrelated PRs (`.agents/skills/poteto-mode/worker.md`). Release-manager may rerun named failing specs only, even a new spec no worker could run.
- **One writer per branch:** findings return to the author; coordinator and verifier never push to the PR branch.
- **Review notes:** on `PASS+NOTES`, comment `verified safe: <evidence>` or `#<issue>` per note before merging.
- **Spec-linked PR (#5834):** verify `architect-pm-work.md`, Shared input rule and State matrix rule.
