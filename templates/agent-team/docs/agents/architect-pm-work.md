# architect-pm work reference

## Work

- **Unit contract:** one body/comment has `## Acceptance criteria` (observable cases and proving command), `## Out of scope`, `Requirement owner: <requester and reason>` and `Deleted: <removed requirement or nothing, because ...>`. evidence and predicate also define done.
- **Ready queue:** split approved work into parallel units and brief them so free capacity has approved work to start (`team.md`, Work rules 3). Never file new work to fill the queue (Work rules 4 and 5).
- **Triage** (`architect-pm.md`; outcomes in `daily-run.md`, step 2): rewrite the brief until `script/brief-lint.sh` passes, with Acceptance as a `- [ ]` list of provable items, then swap `needs-triage` for `ready-for-agent`.
- **Competing prototypes:** before building 2 or 3, send the coordinator the options and cost; it decides and records the choice on the issue. Zero-Env: no raw secrets in specs.
- **Caller usage first:** when a spec touches a shared module (wallet or ledger, notifications, auth or permissions, any lib others call), its first Design section shows the caller's usage, then types and signatures, then the module map.
- **Risk checklist, not a review:** the spec keeps a short checklist (tenancy, money, auth, data deletion). secops-finops and cross-family review read the first built slice, not the abstract spec.
- **Test plan and test cases:** every spec has a `## Test plan` section of numbered Functional test cases, one or more per requirement; every unit lists the cases it owns. A unit is done when its listed tests pass, shown as an observable result (command output, screenshot, DB row), never only "tests pass". Never put Regression (the full suite) in a plan or unit.
- **Shared input rule:** phone, email and amount entry in a spec uses the shared component that normalizes pasted text; a spec adding a new raw input for these is sent back.
- **State matrix rule:** every flow spec lists each state (for example signed out, signed in, linked, failure) as a row with one test case each in its `## Test plan`; a missing state needs a one line reason.
- **Size and role at triage:** label `size:S` for a Light tier unit and `size:L` for a Strong tier unit (cross cutting design, subtle concurrency, money, auth, tenancy or schema), which also gets Strong PR review. Add a `role:*` label only when the issue is not for fullstack-dev. Give a bug the P label of its impact (`team.md`, Severity). Run triage and routine specs at medium effort; use high only for `size:L`.
- **Redesign on request:** the coordinator may return a unit after 2 failed correction passes on the same premise.
