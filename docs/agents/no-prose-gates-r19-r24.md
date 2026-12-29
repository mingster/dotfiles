# Verdict, ship, and check script gates (R19 and R22 through R24)

This reference covers the executable gates added for Batch 3 of the team guide cleanup (#3183). Each check fails closed on violations and prints the missing field or required action.

## R19: Verdict unchecked paths and PASS+NOTES resolution

* `script/post-verdict.sh` inspects the newest non-minimized `Checks:` comment at `--head` before posting a `PASS` or `PASS+NOTES` Verdict. When `Checks:` lists `Unchecked paths:`, every unchecked path must be explicitly named in `--notes`, or `post-verdict.sh` exits 1 and posts nothing. `FAIL` verdicts are not blocked.
* `script/ship.sh` inspects any active `PASS+NOTES` Verdict (both the un-roled QA verdict and `role=secops-finops`). When the Verdict body carries note lines, later non-minimized, non-receipt PR comments must contain at least one `verified safe: <evidence>` or `#<issue>` disposition line per note line, or `ship.sh` refuses the merge. Bare `PASS+NOTES` headers with zero note lines remain accepted.

## R22: Intent roots and UX scar test checks

* `script/check-intent-roots.sh [<repo dir>]` verifies that every tracked `docs/intent/<dir>/spec.md` or `docs/intent/<dir>/tickets.md` has a tracked regular (non-symlink) sibling `docs/intent/<dir>/intent.md`.
* `script/check-ux-scar.sh [--repo <dir>] [--base <ref>] [--head <ref>] [--title <text>] [--body-file <file>] [--bugfix] [<path>...]` verifies that UI/UX bugfix diffs include an added or modified permanent UI invariant or regression test (helper unit tests and deleted tests do not qualify) and rejects unnumbered or sequential filenames under `ux-invariants/` (requiring `ux-<issue>-<slug>.spec.ts`). For Swift files, only UI files count (names matching `Screen`, `Component`, or `View` with case kept, or under `ui`, `view`, `views`, `screen`, `screens`, `component`, or `components`). When a UI/UX bugfix legitimately needs no scar test, add `UX-scar: exempt <reason>` in a commit body (or in the file passed to `--body-file`).
* `script/head-checks.sh` invokes `script/check-intent-roots.sh` whenever the worktree has tracked files under `docs/intent/`, and invokes `script/check-ux-scar.sh` whenever the PR diff touches UI paths or `ux-invariants/`. On `--pr` runs, `head-checks.sh` fetches the PR title and passes it with `--title` so the PR title decides whether the diff is a bugfix (commit subjects are only the fallback when there is no PR, such as `--ref` runs).

## R23: Muggle report and screenshot contract

* `script/check-muggle-report.py [--screenshots-dir <dir>] [--report <file>] [<walk-dir>]` verifies that every file in `screenshots/` is a regular `.png` matching `<seq>-<unit>-<screen>.png` with zero verdict words (`pass`, `fail`, `bug`, `broken`, `hold`, and related judgment tokens), and that every `Finding` or `F1.` / `F2.` block in `report.md` includes all 7 required fields (`Screen`, `Exact taps`, `Before/after PNG`, `Exact words`, `sha`, `Device`, `Persona`) with non-empty values (accepting common label variants such as `Before and after PNG` and `Device / Viewport`).
* `script/muggle-walk-close.sh` runs `script/check-muggle-report.py` before deleting `shared-screenshots/` or archiving the walk folder, leaving disk untouched on failure.

## R24: Store release walk and production approval preflight

* `script/check-store-release-walk.sh --platform <ios|android> --sha <40-hex-sha> (--issue <N> [--repo <owner/name>] | --comments-file <path>)` verifies that the newest active `UX-UI-WALK:` verdict for the target store platform and exact 40-character release SHA is `PASS` with `mode: full` (rejecting `mode: delta`, mismatched platform or SHA, minimized `PASS`, or a superseding `HOLD`, including a short-SHA prefix `HOLD`).
* `script/check-approval-preflight.sh (--file <path> | --namespace <ns>) [--min-ttl <seconds>] [--scope <scope>] [--target <target>] [--component <component>] [--now <epoch>]` checks `approval.json` before production ssh execution and fails closed if the file is missing, invalid, expired, mismatched on scope/target/component, or has less remaining TTL than `--min-ttl` (default 300 seconds).
