# Pipeline gates

Read before changing or running PR checks, reviews, Verdicts, `ship.sh`, protected paths or owner gates. Index: [Agent team reference](team-reference.md).

Size lanes and Redesign rules live in [team.md](../../templates/agent-team/docs/agents/team.md) (Size lanes; the Redesign row).

## Team guideline

### Goal

An agent team that follows the [Matt Pocock](https://github.com/mattpocock/skills) and [pstack](https://github.com/cursor/plugins/tree/main/pstack) skills and their design, in Orca ADE. A unit goes from ready to merged with no agent relaying a message and no human in the loop. Main reaches staging every day by itself. Production needs green swarm live lanes, then the Playground regression while production holds only test data, or the owner's go once a real store is live.

### Principles

* Use Orca, pstack and Matt Pocock skills as they are. Customize only when we must, and record why.
* Improve what exists before adding anything. rule table and scripts must not grow in total.
* Each role takes the shortest path that still reaches the targets.
* When speed and quality conflict, quality wins for money, sign-in, database schema and hooks. Everything else takes the fast lane, and daily staging is the second line of defence.
* State lives only in GitHub and Orca. After a restart the team carries on from there.

### Lifecycle

Each step is one run that does one job and ends. It never waits on a person or another agent. The next run reads GitHub.

```mermaid
flowchart TD
    Req["Request from the owner or Elon"] --> Intake["Intake: architect-pm grills with Elon"]
    Intake --> Design["Design, features only: one document; the owner approves once, at intent acceptance"]
    Intake & Design --> Ready["Issue is ready"]
    Ready --> Build["Build: fullstack-dev, TDD, local checks, pushes and opens PR"]
    Build --> Checks["Actions Checks"]
    Checks --> Review["Actions Review and verifier Verdict (another model family)"]
    Review --> Babysit["5 minute babysit pass"]
    Babysit -->|"Fix needed"| Build
    Babysit --> Ship["Shipping run (script/ship.sh): squash merge and read back"]
    Ship --> Wrap["Wrap-up: daily Orca automation"]
    Ship --> Staging["Staging: daily at 19:00, staging review, full regression"]
    Staging --> Go["Playground regression, or the owner's go once a real store is live"] --> Prod["Production: backup, deploy, smoke"]
```

| Step | Starts when | Who | Done when |
| --- | --- | --- | --- |
| Intake | A request arrives | architect-pm with the coordinator. `ux-uat` joins for UI/UX, `bot:sales-agent` for pricing/marketing copy, support for support matters | Issue is ready, or closed as a duplicate |
| Design | Intake says it is a feature | Same people, with `capture-intent`, grill, spec and units | One document; the owner approves once, when the intent is Accepted, and the spec, its ADRs and its Owner steps files inherit that approval (`team.md`, Owner approval at intent); the owner looks before production. UI work first passes the UI mockup gate (`team.md`): a clickable HTML mockup (Dark and Light, iPad, 390x844 phone) copied to the owner, signed off with `UI-MOCKUP: PASS` by on-demand `ux-uat` (`role:ux`, Opus high or Antigravity `gemini-4-neon-high`) |
| Build | The 5 minute run finds a ready issue that passes the gates | fullstack-dev | Touched checks green locally, PR open and pushed once |
| Actions Checks | Push to a PR | GitHub Actions | Required checks pass (`head-checks` on app repos) |
| Actions Review | Actions Checks pass | `script/pr-review.sh` in GitHub Actions, read only | Bot review comment and `review` status posted |
| Verifier Verdict | Actions Checks pass | `qa-sdet` (another model family, runs parent against head as a user would) | `Verdict: PASS` or `PASS+NOTES` posted via `script/post-verdict.sh` |
| Babysit | 5 minute babysit pass on each open PR in `check` mode | `fleet-watch.py` | Starts one verifier when head-checks passed, the head has a cold `Review: PASS` (or the repo has no online review runner) and no Verdict. The existing fix worker and a Shipping run still cover a failing head and a passing Verdict |
| Shipping run | Checks pass and verifier Verdict matches head `git patch-id` | `script/ship.sh` | Squash merge (`gh pr merge --squash`) and PR read back as merged |
| Worktree cleanup | Twice a day at 10:00 and 22:00 on each Orca host (`--daily`) | Orca automation (`script/wrap-up.sh`) | Finished worktrees, terminals and merged branches read back as gone |
| Staging and review | Daily at 19:00 Taiwan time | `release-manager`, then `qa-sdet`, full regression and, on a UI release, a `muggle` Walk | Latest trunk deployed, swarm live lanes and regression green, `UX-UI-WALK: PASS` on a UI release (or issue opened) |
| Production | Playground regression while production holds only test data; the user's go once a real store is live | `release-manager` | Backup, deploy and smoke pass, or code rolls back |

**Babysit.** Every 5 minutes fleet-watch looks at each open PR once and puts it in one group.

* Ready: checks are green and a verifier PASS covers this head. It starts a Shipping run.
* Missing Verdict: head-checks succeeded, this head has a `Review: PASS` (or the repo has no online review runner) and no Verdict. It starts one verifier (`qa-sdet` from `usage-gate.py pick`, a different agent and model from the builder) once per head. An Antigravity worker, verifiers included, starts only below 90% weekly usage (`worker_ceilings` in `script/usage-gate.config.json`).
* Needs a fix: a conflict with trunk, an unresolved review thread, a review FAIL, a failed head-checks result, or a red check on a file the PR changed. The existing `classify_open_pr` rework start in `issue_scan` starts one fresh fix worker, which fixes, pushes once and ends. Babysit does not start a second one. One PR never has two fix workers at once.
* A pull request that touches an owner-only path is reported to the coordinator once per head and still gets its verifier; only the ship waits for the owner. Drafts are skipped. At most two verifier dispatches run per pass. A new push re-arms that head.
* Anything else waits for the next pass.

**Shipping run.** One run of `script/ship.sh` handles one PR. It merges only when all of these hold:

* The PR is open and mergeable, and every check passed.
* The newest Verdict is PASS or PASS+NOTES, from a real verifier who is not the author.
* The Verdict covers this head, or a rebase of it with the same patch id.
* Changes to intents and the guard logic carry the owner's `Owner-approved:` trailer. Role files, `model-routing.md` and `docs/agents/` merge on a passing Verdict with no trailer (owner decision 2026-11-28).
* Owner-only paths (hooks, `.claude/settings.json`, `*.rules`, `script/lib/protected-paths.sh` and their template copies) wait for the owner. `bin/owner-approve.sh` is never waived.
* A PR that closes a `Sweep:` issue stays within the sweep caps (Sweep lane below).

It squash merges, reads the PR back as merged and ends. If any condition fails, it prints one line saying why and merges nothing.

**Who can send a request.** The user and the coordinator. Sales and support send requests to the coordinator, and the coordinator passes it to architect-pm; only an owner pause in it (money rules and prices, spending) waits on the user.

**Start rule.** An issue starts when it has `ready-for-agent`, evidence and predicate and no blocker, and the usage and load gates pass. The issue scan order is in [Labels](labels.md): a red main or red gate fix, then `P0` or `bug` issues in any repo, then the rest, dotfiles first in each group, then priority, size and age. The owner's order is Work rules 2 in `templates/agent-team/docs/agents/team.md`; the scan does not read the go-live lists yet (#2212). A worker starts only from a complete brief: `Refs` to the issue, evidence and predicate, out of scope, verify and finish. The issue scan takes the newest Agent Brief comment (else the issue body) and adds `Refs`, verify and finish itself. `script/worker-startup.sh` runs `script/brief-lint.sh` once per start (Verify must call `script/checks-local.sh`, which runs the Checks workflow for the changed files) and appends the fixed Finish block; and an issue that fails gets `needs-triage` instead of a worker. A builder brief whose `Allowed files` names an owner gated path (`script/lib/protected-paths.sh`) passes with a `brief-lint: warning:` line that `worker-startup.sh` prints to stderr. A change to the brief goes to the issue, never in a message after the worker is done.

**Sweep lane (#2971).** A sweep repeats one pattern over many files of one platform in one PR. The brief or issue declares it with a line that starts `Sweep: <the pattern in one sentence>`; a mention in prose or in a code fence does not count. `script/brief-lint.sh` exits 1 unless a sweep:

* has a `Size: M` line (a label alone is not enough), never S or L by line or label,
* names at most 15 non-test files one by one, with no folder or glob (tests and `changelog.d/` do not count),
* has a `Tests:` line naming the guard test that covers the swept files,
* stays on one platform (Web, iOS or Android, read from the file paths) in one repo,
* names one pattern in one sentence.

Verify briefs and the briefs fleet-watch writes itself are not checked. `script/ship.sh` reads the same line from the body of each issue the PR closes (not from its comments, so put it in the body) and refuses, in every lane, a diff over 15 non-test files or 150 non-test changed lines (added plus deleted). A sweep that touches a UI path always needs its cross-family verifier's Verdict: `--mechanical` refuses it, and a `size:S` label does not waive it.

**Failure.** A worker with no progress for 30 minutes restarts once. The same error fixed 3 times stops the work. Review sends a PR back at most 2 times. Past any limit a label goes to the coordinator.

**Worktree cleanup.** A finished worker loses its terminal and worktree. A merged or closed PR loses its branches and anything left. Work that exists nowhere else is kept and listed for the coordinator.

**Deploy safety.** Schema changes stay backward compatible. Production always backs up first, and a failed backup stops the deploy. If smoke fails, code rolls back by itself, and the database waits for the user.

### Testing process: Gate, Walk, Audit

Three tests, each with its own question. The rule is `team.md`, Testing standard; the steps are the `ux-ui-walk` and `muggle-audit` skills.

| Test | Question | Who | When | Result |
| --- | --- | --- | --- | --- |
| Gate | Is it broken? | Scripts, owned by `qa-sdet` | Every PR (`head-checks`), the full regression run beside each staging deploy, and the Area Gate before an Audit | Pass or fail. A red PR does not merge, a red regression blocks production of that sha, a red Area Gate stops the Audit |
| Walk | Can a real person finish the job after this change? | One code-blind `muggle` per platform (Antigravity `gemini-4-neon-high`, then Claude Opus medium, then queue). `qa-sdet` stages the device, confirms each finding and posts the verdict | DELTA on every UI release, FULL weekly and before a major or store release | `UX-UI-WALK: PASS` or `UX-UI-WALK: HOLD` per platform, with `mode:`, `platform:` and `sha:` |
| Audit | Is this area too hard for a first-day user? | Two `muggle` workers sequentially: Muggle #1 on Antigravity `gemini-4-neon-high`, then Muggle #2 on Claude Opus medium reusing a copy of #1's raw screenshots (never its report), on a real Simulator and Emulator | On demand, after a green Area Gate | One owner decision brief, then a spec and tickets |

```mermaid
flowchart TD
    subgraph PRE["Design and build"]
        Intent["Intent and grill (Elon and architect-pm on different model families)"]
        Mock["UI mockup gate, UI work only (ux-uat: UI-MOCKUP: PASS)"]
        Dev["Build with its own tests (fullstack-dev)"]
        Intent --> Mock --> Dev
    end

    subgraph PRGATE["Gate on every PR"]
        HC["head-checks (unit, contract and static checks)"]
        Rev["Cold review on another model (Review: PASS)"]
        Ver["Verdict from another model family (qa-sdet, plus secops-finops for money and auth)"]
        Ship["ship.sh merges to main"]
        HC --> Rev --> Ver --> Ship
    end

    subgraph REL["Release: regression and Walk in parallel"]
        Stg["Deploy to staging (deploy/staging: pending)"]
        Reg["Full regression run on the same sha"]
        Smoke["Smoke check (qa-sdet: Smoke passed)"]
        Lanes["swarm live lanes (no open P0 or P1)"]
        IsUI{"UI release?"}
        Prep["qa-sdet stages signed out devices and test stores"]
        Walk["Walk by a code-blind muggle, one per platform (DELTA per UI release, FULL weekly and before a major or store release)"]
        Conf{"Confirmed confusion on a changed screen, stuck or lost anywhere, or an open P0 or P1?"}
        Warn["UX-UI-WALK: PASS. Other findings are warnings to Elon and the owner"]
        Hold["HOLD or red: qa-sdet files the confirmed fix"]
        Join{"Everything green on this sha?"}
        Go["deploy/staging: success"]
        Prod["Production, after the Playground regression, or the owner's go once a real store is live"]
        Stg --> Reg --> Join
        Stg --> Smoke --> Lanes --> Join
        Smoke --> IsUI
        IsUI -->|"No"| Join
        IsUI -->|"Yes"| Prep --> Walk --> Conf
        Conf -->|"Yes (UX-UI-WALK: HOLD)"| Hold
        Conf -->|"No"| Warn --> Join
        Join -->|"No"| Hold
        Join -->|"Yes"| Go --> Prod
    end

    subgraph AUD["Audit on demand (/muggle-audit)"]
        Scope["Phase 1: scope, persona, platforms and jobs"]
        Area["Phase 2: Area Gate scripts (qa-sdet)"]
        AreaOk{"Broken function?"}
        Stop["Stop: nobody audits a broken screen"]
        Stage["Green: warnings go to Elon and the owner, qa-sdet stages a Day-0 and a rush-hour store"]
        Two["Phase 3: Muggle #1 (Antigravity gemini-4-neon-high), then Muggle #2 (Claude Opus medium, reusing #1's raw screenshots, never its report), real Simulator and Emulator"]
        Syn["Phase 4: qa-sdet confirms in code, then one owner decision"]
        Spec["Phase 5: spec and tickets (architect-pm)"]
        Scope --> Area --> AreaOk
        AreaOk -->|"Red"| Stop
        AreaOk -->|"Green"| Stage --> Two --> Syn --> Spec
    end

    Dev --> HC
    HC -->|"Fail"| Dev
    Rev -->|"Fail"| Dev
    Ver -->|"Fail"| Dev
    Ship --> Stg
    Hold --> Dev
    Stop -->|"Fix, then run the Area Gate again"| Dev
    Spec --> Dev
```

* **Confusion holds the release.** One confirmed moment of confusion on a changed screen is a HOLD, not a note. So is a stuck or lost finding on any screen, an open P0 or P1, or a required check that was not run. Every other confirmed finding is a warning: it goes to Elon and the owner and blocks nothing.
* **The Walk does not wait for regression.** Both start from the same staging deploy (the Walk after `Smoke passed`) and both must pass before `deploy/staging` turns `success`. A failure blocks production of that sha only; staging stays up.
* **Stop if red.** A red Area Gate stops the Audit until the function works again. The only override is an issue number that names who accepted the red result and why. A project with no Area Gate command in its `docs/agents/team-facts.md` gets no Audit.
* **The walker is blind.** A `muggle` starts in an empty scratch folder with a persona, the jobs, a device and the sha. The Walk runs on Antigravity `gemini-4-neon-high`, then Claude Opus medium, then queues; an Audit runs Muggle #1 on `gemini-4-neon-high`, then Muggle #2 on Claude Opus medium reusing a copy of #1's raw screenshots (never its report). Never Sonnet, a light model or Grok (owner 2026-12-28, #3147). Only a Claude `muggle` runs the blind hook that denies every read outside that folder and every `gh`, `git`, `curl` and `ssh` call (#1940); an Antigravity `muggle` is held by its brief and its empty folder.
* **Store submission.** An App Store or Google Play submission needs `UX-UI-WALK: PASS` with `mode: full` for its platform at the release sha.
* **Not every PR needs a Verdict.** Docs, tier 0 and `size:S` PRs, and the `size:M` cases that `team.md` lists under Size lanes, merge on `Review: PASS` and green Checks.

"Playground" in these docs is the shared templates' name for a project's staging site. Each project names its own site, devices, persona cards and Area Gate command in `docs/agents/team-facts.md`, `docs/agents/deploy-facts.md` and `docs/agents/ui-walk-facts.md`.

### Roles

| Role | Job |
| --- | --- |
| User | Decides the items listed under User decisions |
| The coordinator (`elon`) | The user's window and only contact. Off the main line: the lifecycle runs without it. Answers "what now" and "recap", handles exceptions, sets priorities weekly |
| `architect-pm` | Intake, the design document, the weekly list, full audits. Always on another model family than the coordinator (`--avoid-family`) |
| `fullstack-dev` | Builds one unit with tests by TDD |
| `qa-sdet` | Verifier Verdict, Playwright runs, the Gate scripts, the Walk stage and verdict, and the swarm live lanes |
| `release-manager` | Staging on schedule, production after the Playground regression, or on the owner's go once a real store is live |
| `secops-finops` | Its check is part of Strong review. Weekly reconciliation |
| `sales-marketing` | Always-on `bot:sales-agent` charter for positioning, public pricing and marketing copy, store listings, campaigns, and inbound leads. Sends requests to the coordinator |
| `ux-uat` | On-demand `role:ux` (never a bot): interactive HTML mockups and `UI-MOCKUP: PASS`, design system review, the taste review of Walk screenshots, and demo store data polishing. Walks no live screen |
| `muggle` | On-demand, no label, started by hand: the code-blind walker for the Walk and the Audit. Reports findings to the coordinator; `qa-sdet` confirms and files them |
| `support-csm` | Joins the grill for support matters. Sends requests to the coordinator. Replies go out only after the owner approves |

### Team files

The team docs live once, in `~/dotfiles/templates/agent-team/`. Role files and skills read them there by path.

A project owns five files in its `docs/agents/`, because shared skills, scripts and hooks read them by a fixed path:

* `issue-tracker.md`, `triage-labels.md`, `domain.md`: read by the Matt Pocock skills and `script/agent-team.sh project`.
* `team-facts.md`: the project's own team facts, such as hosts, lanes, times and its differences from `team.md`.
* `deploy-facts.md`: deploy targets and production hosts, read by the deploy skill.

`agent-team.sh sync` also renders `team.md`, `elon-dispatch.md` and `release-manager-work.md` there. They are generated: never edit them in the project, `agent-team.sh check` reports a changed one as drift.

Anything else in a project's `docs/agents/` is a special case that needs the coordinator's approval, recorded in an ADR. Area notes go in `docs/<area>/`, history stays in git and GitHub, and learnings go to auto memory.

### User decisions

Money rules and prices, spending and contracts, customer messages, irreversible data deletion, production deploy once a real store is live, and one look at a new feature, page or other UI work (the UI mockup gate copy, or a screen before production; owner, coordinator chat 2026-11-13 and #2675; the Owner pauses row in `templates/agent-team/docs/agents/team.md`). Nothing else interrupts the user.

### Review

Shipping follows the Verdict at once: the verifier passes `--ship` to `post-verdict.sh`, which runs `ship.sh` at the exact head (ship.sh's gates stay the authority) and reports a refusal in its `worker_done`. As a fallback, fleet-watch ships a PR whose PASS Verdict is at the current head and at least 30 seconds old (`SHIP_FALLBACK_AFTER = 30`), or immediately once a non-minimized post-verdict `verified safe:` or `Countersign:` comment lands. A gate refusal waits for a new head or changed gate fingerprint; a transient refusal (GitHub, network, or clock) retries up to 3 tries in all per head (`SHIP_RETRY_MAX = 3`), 2 minutes apart (`SHIP_RETRY_AFTER = 2 * 60`). Each refusal is reported in the digest (with remaining retries when transient). When the latest push Checks run on main fails, fleet-watch files or reuses a P1 issue `main red: <run id>` once per run id and the issue scan starts its fixer ahead of every other issue; the fix PR body carries `Fixes main: <run id>` (`script/check-main-fix.sh`, run by `checks-local.sh`). `script/check-pr-body-issues.sh` (run by `checks-local.sh` and `pr-review.sh`) refuses a body that does not close or refer to each issue number in the PR title, or that closes a number missing from this repo (a body pasted from another repo's PR).

**Red gate (#1746).** A broken shared gate gets one fixer at once, like red main. A gate tool that fails for its own reason prints `infra: <tool>: <reason>` and exits nonzero (`run-scoped-tests.py` on a usage error or crash, `remote-heavy.sh` on a usage error, and a test database preflight prints a bare `infra: <reason>`, which names the tool `test-database`). A test failure never prints it. `head-checks.sh` sees the line in a failed step, ends the run as `Checks: INFRA`, and `script/red-gate.py` files or comments on one open issue `red gate: <tool>` (P1, ready-for-agent, with the failing output). The receipt carries `blocked by red gate #<n> (<tool>)` on its second line. The issue scan starts a `red gate:` issue ahead of every other issue, like `main red:`. While that issue is open, fleet-watch does not rerun head checks for a PR whose newest INFRA receipt names it (log token `head_checks_red_gate`); closing the issue lets the rerun happen. The red main rule is unchanged.

**Shared database drift (#1745).** `.agents/head-checks.conf` may carry two optional lines. `# db-preflight: <command>` runs once in `head-checks.sh` before the first database step, under its own `Command:` line. A non zero exit ends the run as `Checks: INFRA` with `infra: shared database behind main, not this PR`, which the red gate rule above files as `red gate: test-database`. `# post-merge-schema: <command>` with `# schema-paths: <glob> ...` (space separated bash globs on repo relative paths) runs in `ship.sh` after a merge whose diff touches a watched path, with `SHIP_PR` and `SHIP_MERGE_SHA` set and a cut off of `SHIP_POST_MERGE_TIMEOUT` seconds (default 900). One `post-merge schema:` line goes to the ship output. A failure files or updates the same red gate issue, and never undoes the merge or changes ship's exit code.

**Red main hold stays (#1732).** A PR that does not touch the files the red run tested still waits for a green main run. In the 48 hours to 2026-11-24 only 1 of 112 PRs overlapped a red main run (#1663, 62.3 minutes, the longest wait), and main was red in 2 of 122 runs. A push run on main tests only the files that push changed, so a green run after an unrelated merge would hide the red one, and the next fixer would chase a failure with a second suspect. The cost is rare and short, so `ship.sh` step 2b keeps refusing every PR except one that carries `Fixes main: <run id>` and touches what that run tested. Reopen this when `script/verdict-to-merge.py` shows more than 5% of PRs with the `main-red` cause in a week.

A PR owner never reviews its own PR. Review has two layers after Actions Checks pass: the read only bot review in Actions (`script/pr-review.sh`) and the verifier Verdict (`qa-sdet` from another model family running the change as a user would, parent against head, posted via `script/post-verdict.sh`). Review checks the diff against `## Scope` and answers three questions: does the diff meet each acceptance line, is there a real bug, would the new test go red without the fix. The first round lists every finding; later rounds check only earlier points plus the new diff. Style is never a FAIL. The review prompt (`script/review-prompt.txt`) also fails a PR that breaks No Silent Spec Overwrite (kind (7): a theme, cleanup or refactor that weakens an approved screen distinction or spec requirement, `team.md`, #2858) or causes a careless ripple (kind (8): a duplicate producer such as a second seed, import, cron, backfill, sync or config source for the same records, a dropped source field when mapping, importing or seeding records without stating it in the PR text, or an unmigrated consumer in `head/` that still uses a removed or renamed i18n key, error text or UI contract, #3248). Kind (8) counts as introduced or exposed by the diff even when the broken file is untouched, and is never `mechanical` (so it lands on `Class: design`, with `repeat` still winning when an earlier FAIL named it). A flake reruns the job once, never an empty commit.

Standard depth is one read. Strong depth adds a stronger model and the security check for money, sign-in, schema, hooks and workflows. A script picks the depth from the file list. Changes only to docs and changelog, and tier 0 PRs, take the docs lane. `pr-review.sh` runs a cold review on the first run (using the light reviewer tier unless a protected path or a `size:M`, `size:L`, or `review-strong` label applies), and `ship.sh` lands them on a cold `Review: PASS model=<name>` at the head. `Review: PASS` with `model=none` (or no model) is only an old receipt, not a cold review. `pr-review.sh` never posts `model=none` and still runs a cold review over an old one, while `ship.sh` still requires a `Verdict: PASS` (or `PASS+NOTES`) at the head for such a receipt and fleet-watch starts that verifier (#2025, #3464).

## Tools

### Checks, review and merge

| Tool | Purpose |
| --- | --- |
| `script/pr-review.sh` | Runs the read only cold PR review on the self hosted `Review` runner after GitHub Actions `Checks` pass (uses `script/review-prompt.txt`). It exits 1 before any agent runs when the PR body fails `pr-body-gate.py` (given the PR diff, so the `Readers:` rule applies, #1882), so a builder fixes `## Self-check` before `worker_done`, not at `ship.sh`. Every FAIL comment carries line 2 `Class: <mechanical, lazy-test, repeat or design> agent=<reviewer agent>`, written by the script from the reviewer's `Class:` line (missing means `design`, a `Still broken:` line means `repeat`). Cap (#2559): the third FAIL, or a second FAIL that is not `mechanical`, adds `needs-redesign` and `Redesign due:`; a second `mechanical` FAIL allows one more patch. With the label on, a `Redesign due:` line posted, or three FAIL comments, it exits 3 before posting or reviewing, with no bypass. Fix round: when the newest earlier Review or Verdict on another head is a FAIL, the reviewer gets `prior-fails.md` (every earlier FAIL), `incr.patch` (the compare from the failed head, only when it is an ancestor) and a block asking for `Fixed:` or `Still broken:` per earlier finding, and the same reviewer is preferred when the usage gate returns it within 4 picks. A PASS that lists `Still broken:` is malformed. Tree (#2942, #3248): a small safe diff keeps the changed-files checkout only when it touches no visual baseline, shared design token, or producer or wording file (seed, import, backfill, cron, sync, locale, `lang/`, `messages/` or strings files), and every line it removes outside tests and docs is plain ASCII code (brackets and punctuation, a plain keyword statement, call or assignment without quotes or dots, an import, or an empty tag after stripping `class`/`className`); any other removed line, any empty or unreadable diff (or a `grep` error), and every other PR get the full tree with `git archive` from a local clone whose `origin` is the PR's repo (the repo it runs in, `issue_scan.repo_roots` or the top level `repo_roots` in the `FLEET_WATCH_CONFIG` file, then `~/projects/<repo name>`), and from GitHub when no clone holds the exact head. The clone gains objects only. Time: one call gets 300 s on the small checkout and 480 s on the full tree (`PR_REVIEW_WALL_TIMEOUT_SEC` overrides both), all attempts of one cold review share 900 s, and a new attempt needs 120 s left. Every run that reached the fetch prints one `review_timing` line on stderr with the source, the size, the seconds per phase, the attempts and the result. |
| `script/live-check-server.sh` | Takes a lock on the live-check host (waiting up to 30 minutes), reuses one running dev server on latest `main` when healthy (starting it once if not), and releases the lock after without stopping the shared server. Exit 3 means the host is not set up: no checkout is configured, so add `live_check_server.<repo>.dir` to the host's `script/ship.local.json` (see the header comment of the script). The Verdict then reports the phone check as blocked, not skipped. |
| `script/coordinator-publication.sh` | Pushes an explicit engineering branch (`--branch <branch> --worktree <path>`) and opens or updates its PR after validating `Closes #<n>`, `## Verification` bullets, and zero `.env` secrets. |
| `script/head-checks.sh` | Runs a repo's `.agents/head-checks.conf` checklist once on a trial merge of the PR head with `main` in a throwaway worktree; in other repos, Playwright, build and regression steps wait on `heavy-gate.sh` at weight 2 and type check steps at weight 1. A step that needs Postgres runs on the database host, and a database step that ran no tests or a host that is busy reports INFRA (rerun, no rework). In a GitHub Actions job (`GITHUB_ACTIONS=true` with parent PID above 1), if the CI job's shell is cancelled, `head-checks.sh` detects the parent change and signals itself with `TERM`, running its normal cleanup to stop the step group, release its `heavy-gate.py` queue entry or slot, remove locks and its worktree, and exit nonzero without posting `Checks: PASS`. After `Checks: PASS` posts on an open PR, it triggers `script/pr-review.sh <pr> <head_sha>` immediately in a detached logged run guarded by a per head lock and existing Review comment checks (`receipt-state.py`), unless `HEAD_CHECKS_TRIGGER_REVIEW=0`. Any trigger error is logged and never changes the `Checks: PASS` exit code. |
| `script/dotfiles-sync.sh` | Fast-forwards `~/dotfiles` when it is on main, clean and behind, with the rule `session-sync.sh` uses; a dirty, diverged or offline checkout prints one line and the job still runs. A project workflow that runs `$HOME/dotfiles/script/head-checks.sh` (or any other dotfiles script) on a self-hosted runner calls `bash "$HOME/dotfiles/script/dotfiles-sync.sh"` as its first step. |
| `script/head-checks-tsc.sh` | TypeScript check helper invoked by `head-checks.sh` profiles. |
| `script/post-verdict.sh` | Validates and posts a canonical `Verdict: PASS|PASS+NOTES|FAIL head=<sha> verifier=<id> author=<id>` comment and `review` status on a PR, refusing self-review and a stale head (#1386). `--ship` runs `ship.sh` after a PASS, in the repo's own checkout (#1836). |
| `script/ship.sh` | Shipping run: verifies required checks and matching `git patch-id` Verdict, merges with `gh pr merge --squash`, and reads the PR back as `MERGED`. Holds a `Sweep:` PR to 15 non-test files and 150 non-test lines, and `--mechanical` to a cold `Review: PASS` at the head (#2971). |

### Gates, approvals, overlays and installers

| Tool | Purpose |
| --- | --- |
| `script/check-project-names.sh` | The one checker for project, host and company names in this public repo. Run by the `commit-msg` hook, `checks-local.sh` (worker self-check) and `ship.sh`. It reads the private pattern file `~/.config/dotfiles/project-names.pattern` (`$XDG_CONFIG_HOME/dotfiles/project-names.pattern`); `NO_PROJECT_NAMES_FILE` points it at another file. A missing file fails, unless `--allow-missing` (hook and CI) prints `SKIPPED`. A failing PR: run `bash script/check-project-names.sh --show-match --changed origin/main --commits origin/main..HEAD` and reword each match. |
| `.githooks/pre-push` | Refuses a push to `main`, `production` or `staging` when `CLAUDECODE` or `ORCA_TERMINAL_HANDLE` is set. Agents merge with `script/ship.sh` instead, which uses `gh pr merge` and runs no push. `install.sh` sets `core.hooksPath` to `.githooks`. Tested by `script/tests/pre-push-hook.test.sh`. |
| `script/check-dotfiles-fresh.sh` | Fails when `worker-startup.sh`, `ship.sh`, or `head-checks.sh` does not source `lib/dotfiles-fresh.sh`. Run by `checks-local.sh`. |
| `script/script-test-skip.list` | Script tests hosted CI skips, one `<path> <reason>` per line. `script/checks-local.sh` on macOS runs the entries whose reason ends `rerun on macOS` and still skips the rest, so a failure there fails the check. A heavy-gate test runs on macOS only after it sets a temp `HOME` (the lock lives in `$HOME/.cache/heavy-gate`) and passes; `heavy-gate.test.sh` waits on #1665. No GitHub Actions macOS job (owner, 2026-11-23). |
| `script/approval-root-setup.sh` | Owner run, once per host, with sudo: creates the root owned approval folder and installs `approval-write.sh` with sudo asking every time. |
| `script/approval-write.sh` | Writes one owner approval file as root, from the copy `approval-root-setup.sh` installs. Called through sudo by `bin/owner-approve.sh`. |
| `script/approval-sign.sh` | Owner run: signs approvals and moves secrets into the Keychain behind Touch ID. Never run by a worker. |
| `script/apply-local-overlay.py` | Prints a JSON file merged with an untracked local overlay (project names, hosts, paths). Called by `ship.sh`, `post-verdict.sh`, `template-sync-pr.sh` and `live-check-server.sh`. |
| `script/apply-ide-overlay.py` | Prints an IDE settings file with list items (such as `cSpell.userWords`) added from an untracked overlay. Called by `setup-antigravity.sh` and `link-cursor-user.sh`. |
| `script/receipt-state.py` | Finds the newest Checks, Review or Verdict comment at an exact head. Called by `fleet-watch.py` and `coordinator-publication.sh`. |
| `script/worker-preamble.py` | Resolves the `poteto-mode`, `ORCA-ADAPTER` and role file paths for a worker brief, and adds the PR body rule: run `script/check-pr-body.sh` and the repo's own `bin/check-pr-body.sh` before `gh pr create`. Claude has a hook for this (`rule-checks.py`), other agents do not (#3016). The template `bin/pre-pr-check.sh --pr-body <file>` runs both. Called by `worker-startup.sh`, `fleet-watch.py` and `select-changed-script-tests.sh`. |
| `script/dotfiles-unblocked.py` | Drops issues whose body says `Blocked by #N` with #N still open or unreadable, using fleet-watch's own blocker parser. Called by the dotfiles first gate in `worker-startup.sh`. |
| `script/agy-signin.py` | Matches the Antigravity sign-in screen and keeps the per host `agy-unavailable` mark. Called by `worker-startup.sh` and `fleet-watch.py`. |
| `script/fleet-watch-record.py` | Records the Orca and `gh` replies that the fleet watch tests replay. Run by hand, `--dry` first. |
| `script/install_asdf.sh`, `script/install_node.sh`, `script/install_java_dev.sh` | Install `asdf`, Node.js (version from `.tool-versions`) and Java through `asdf`. Called by the `system_setup.sh` of each platform and `weekly-update.sh` (Node). |
| `script/install_aws_cli.sh`, `script/install_gcloud.sh`, `script/install_zed.sh` | Install the AWS CLI v2, the Google Cloud CLI and the Zed editor when missing. Called by the `system_setup.sh` of each platform. |

`script/tests/script-docs-coverage.test.sh` fails when a `script/*.sh`, `*.py` or `*.ts` file is named in no doc. Add a row here for a new script, or list it in the test's exempt list.

## Blocked scripts in the Bash guard

`.claude/hooks/guard-config.json` can name scripts that only the deploy wrapper may run. `blocked_scripts` is a list of script names (a path is cut to its file name). `blocked_script_reasons` maps a script name to the text the guard shows when it denies that script. A script with no entry gets a generic reason that names the script and does not say "deploy pipeline".

The guard reads the command text and does not run it. Four shapes cannot be resolved from the text alone, so they are known limits (#1389, Elon decision, option C):

1. A script name that comes from an external or positional variable, with no literal blocked name in the command.
2. A name read from a file or from stdin.
3. A `printf` with a format string that is not a literal, building the name by substitution.
4. Copying or symlinking a blocked script to a new name, then running the new name.

Closing these would need the guard to run or rewrite the command (a realpath check or an environment token). That is not planned. The wrapper's own runtime approval gates stop a blocked script that gets past the text check.

## Merging through ship.sh

The PR owner runs `script/ship.sh --repo owner/name --pr N` on its own PR; a stack lands bottom up
(add `--mechanical` for a pure substitution or deletion, `--verdict-from <owner/dotfiles#N>` for
generated team copies that are not the current template render). No merge worker is dispatched.
`--mechanical` needs no Verdict, but the newest Review at the exact PR head must be a cold `Review: PASS model=<name>`
(#2971). No Review, `model=none`, a PASS at another head, an edited or minimized PASS, or a newer FAIL refuses.
Some project files are merged by sync, not copied: `.claude/hooks/guard-config.json` (project keys kept, template
defaults filled in) and `.claude/settings.json` (compiled from the template and `.claude/settings.project.json`).
`.claude/settings.project.json` may also carry `enabledPlugins` and `skillOverrides` objects. Sync merges them over the template's values, so a project can turn off a plugin or a skill without editing the compiled file (#1403).
They are not byte renders. `--verdict-from` runs `agent-team.sh sync` on the base tree against the dotfiles tree at
the pin, and counts such a file as a generated team copy only when the head equals that result. A changed, removed
or new project key is a real edit and is refused (#1366, #1374). A new merged file needs one entry in
`MERGED_FILES` in `script/ship.sh`.
A kept `.claude/hooks/guard-bash.py` and `.claude/hooks/tests/test_guard_bash.py` belong to the project, with one
exception: a copy that equals an older template release is a stale stock copy, so sync rewrites it to the current
template and `check` (also `check --pinned`, which reads releases from the dotfiles history up to the pin) reports
it (#1392). A copy no template release had is a customization and stays (#1179). Both files are merged files in
`ship.sh`: `--verdict-from` accepts a head that equals the sync result for the base file, and a project PR that
edits them is an ordinary protected hook edit, not a generated copy.
The script refuses unless the PR is open, mergeable, every required check is SUCCESS and the
newest Verdict is PASS (carried across a rebase by `git patch-id`). It also refuses user
only files (`.claude/hooks/`, `.claude/settings.json`, `bin/owner-approve.sh`, `*.rules`,
and intents that become Accepted) until #1018 lands. Under the pause list a role or hook change
merges on a passing non-author Verdict with the coordinator's approval, and the owner approves
only one that loosens a safety limit (the protected paths rule above). On the generated lane, a pure deletion of a canonical
role file or of a shared hook copy that `agent-team.sh check` flags may ride along with the
generated copies. On the verdict lane, a generated copy is accepted when its content at the
head equals the template render at dotfiles `origin/main`, using the same `{{PROJECT_NAME}}`
substitution as `agent-team.sh`, or when the path is a deletion `agent-team.sh check` demands.
A copy that differs from that render still needs `--verdict-from`. An Accepted intent passes when every commit
in the PR that touches that intent file carries a non-empty `Owner-approved: <owner> <date>
(<where approved>)` trailer, meaning the approver already accepted it in chat; one commit without
it refuses the PR. A `docs/intent/<folder>/spec.md` that becomes Accepted also passes with
`Owner-approved: intent <owner/repo>#<PR> accepted <date>`, when every commit touching it carries
that trailer, the cited PR is merged, and that PR added the sibling `intent.md` in the same folder
which says Accepted on that date on the default branch (`script/lib/protected-paths.sh`). A gated
file that the spec beside an Accepted intent lists under `## Owner steps` also passes with that same
intent trailer, when the cited PR is merged, its intent says Accepted on that date and the file is
in that list. The intent trailer never covers hooks, `settings.json`, the approval tooling or
accepting an `intent.md`, which keep the owner's own plain trailer. For intent folders dated
`2026-12-31` or later, when `intent.md` is Accepted, `script/check-intent-roots.sh` (run by
`script/head-checks.sh`) requires `spec.md` to use either `Status: ... Accepted ...` (for example
`Status: Proposed <YYYY-MM-DD> · Accepted <YYYY-MM-DD> (inherits intent)`) or
`Status: Proposed <YYYY-MM-DD> (open: <question>)`; older folders are not checked. In an agent team
the owner approves once, when the intent is Accepted; the spec, its ADRs and its Owner steps files
inherit that approval through that trailer (`team.md`, Owner approval at intent).
It squash merges and reads the PR back as `MERGED`.

## Builder gates (#1675, #1676, #1678)

| Script | What it does |
|--------|-------------|
| `script/check-builder-review.sh <pr> <sha>` (or `--worktree <dir>`) | Exits 1 unless the PR has a `Review: PASS head=<sha>` comment at that head or a qa `Verdict: PASS` or `PASS+NOTES` at that exact head, and prints `bash ~/dotfiles/script/pr-review.sh <pr> <sha>`. The Verdict counts because `ship.sh` merges on it without a Review PASS, and `pr-review.sh` says `head already reviewed` for the same Verdict instead of paying for a second review (#2931). In both scripts the newest qa Verdict decides and must name its verifier agent and model. A Verdict FAIL, a Verdict at another head, an edited or minimized PASS, one by the author or one with `role=` satisfies nothing, and `pr-review.sh` reviews that head unless it already has a Review. A `Review: FAIL` at the head still refuses the builder, whatever the Verdict says. A builder runs `pr-review.sh` itself (it starts a fresh cold reviewer); FAIL means fix, push, rerun. |
| `script/check-pr-body.sh [--issue <n>] [--title <PR title>] [--repo <owner/name>] [--diff <file>] [--asked yes\|no] [--branch <name>] <body file>` | With `--branch <user>/issue-<N>` the body must close #N, and a Closes line naming only other numbers is refused (#2106). Runs `pr-body-gate.py` before the PR opens (with `--title`, also `check-pr-body-issues.sh`, so a body that skips a title issue is refused) and names the missing section (closing line, `Builder:` line, `## Self-check` with a command and its output). The diff for the `Readers:` rule is `--diff`, else the checkout's branch diff against `origin/main`; `--asked no` turns on the `Decisions:` rule (#1882). A `Readers:` list must have no blank lines inside it (a blank line truncates inline `Readers:`), and each bullet needs a test file path (such as `*.test.*` or `test_*.py`) or `because` or `reason`; failures name the exact missing symbols, bare bullets and blank line truncation (#2347). An inline `Readers:` (or other inline `<label>:`) block stops at sibling metadata labels (`Perf:`, `Mobile parity:`, `Decisions:`, `Builder:`, `Tests:`, `Checks:`) even without a blank line, and `changed_definitions` ignores a Python `def` hunk header when every added or removed line in the hunk is at column 0 (#3269). Then it reads the linked issue (`--issue`, else the first `Closes`, `Fixes`, `Resolves` or `Refs` line, with `gh api`) and refuses unless each box under the issue's `## Acceptance` has its own `## Self-check` list entry holding the box's first 4 words (text in code fences and outside the section does not count) (#2334). A failed issue lookup refuses, naming the issue. `coordinator-publication.sh` (after its origin, fetch and env checks, with `GH_HOST=github.com`) and the `create-pr` skill run it. The builder brief's Finish block lists the required sections. |
| `script/check-issue-overlap.sh [--repo r] [--spec file] <issue>` | Prints each file in the issue's Allowed files that is also in an open `status:進行中` issue's Allowed files or an open PR's file list, and exits 1. `worker-startup.sh` runs it for builder starts and refuses unless `--allow-overlap REASON`. The architect-pm role and `team.md` Issue budget are to run it before filing (owner gated change, pending). It also warns, without refusing, when the Allowed files mix owner reviewed files (hooks, settings, rules, `protected-paths.sh` and `docs/intent/`, as in #2061) with code: file two issues, the doc one blocked by the code one (#1748). The config key `overlap_shared_paths` (globs in `$FLEET_WATCH_CONFIG` or `~/.config/fleet-watch/config.json`) names shared append-only files such as locale files: an overlap on one is ignored and printed (#2050). Locale dictionaries (`locales/*/translation.json` at any depth, #2521) and the `changelog.d/` directory entry (at any depth, #2982) are exempt by default without config, while exact duplicate fragment filenames (such as two issues naming `changelog.d/999-same.md`) still overlap. |
