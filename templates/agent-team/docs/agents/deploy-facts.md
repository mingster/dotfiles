# Deploy facts

Project-owned deploy facts read by `/deploy` (keep headings intact).

## Repository

* GitHub: `<owner>/{{PROJECT_NAME}}`, default branch: `main`.
* Decision record: `<ADR>`.

## Components

One row per deployable component (single row omits component argument).

| Component | Folder | Stage branches | Status contexts | local | staging | production | Smoke check |
| --- | --- | --- | --- | --- | --- | --- | --- |
| app | repo root | `staging`, `production` | `deploy/local`, `deploy/staging`, `deploy/production` | worktree on Mac | `<staging host>` | `<production host>` | qa-sdet |

## Production window

* `<for example 15:00 to 17:00 Asia/Taipei, or none>`.
* One deploy at a time: `<lock or shared host, or none>`.

## local

* Worktree path: `.claude/worktrees/deploy-local`.
* Env file: `<path>`. Allowed DBs: `<localhost or _test only>`. Masking tool: `<path, or none>`.
* Port: `<port>`.
* Steps in order: `<install>`, `<schema sync>`, `<lint>`, `<test>`, `<regression>`.

## staging

* Deploy command: `<git push or wrapper>`.
* Build wait: `<how, timeout>`.
* Health URL (200): `<url>`.
* Migrations: `<how applied, or none>`.

## production

* Production data: production holds only test data
* Deploy command: `<command>`. User-only overrides: `<env flags, or none>`.
* Host SHA check: `<command>`.
* Schema diff: `<git diff command>`.
* Interruptions: `<downtime, restarts>`.

### Production prerequisites

Delete if no production database. `release-manager` applies SQL and secrets through project scripts inside user approval (user never runs SQL).

* SQL script: `<e.g. bin/apply-production-sql.sh <component> <sha> --dry-run <db> <files>>` (dry run first, then apply).
* Secret script: `<e.g. bin/set-production-secret.sh <component> <sha> <KEY>>`; allowed keys: `<list>`.
* Approval scope: `<e.g. bin/owner-approve.sh promote <component> <sha> --schema --apply>`, valid `<minutes>`, one component + full SHA.
* Migration login and preflight: `<least privilege login, store, preflight command or none>`.
* Ledger: `<applied SQL table/file and changed-file handling>`.
* Backup before first write: `<how made, verified, stored>` (failed backup stops run).
* One-time owner dry run: `<command and pass date>`.

## Owner approval

* **Host preflight** before any production host job (promote, SQL, secrets, rollback, ssh): verify user approval scope (`host`, `promote`, or `rollback`) and remaining validity covers the job; if missing, expired, wrong scope, or too short, stop before first ssh and ask coordinator for a fresh approval. While production holds only test data, a non-force production push needs no approval. A rollback is a force push and still needs the owner's go. Host, SQL, and secrets still do.
* Once a real store is live, production releases require owner go; before that, non-force production pushes run after Playground regression passes.
* Approval script: `<e.g. bin/owner-approve.sh <component> <sha>, or none>` (owner runs it).

## Host status

* `<command printing what each host runs, or none>`.

## Rollback

* `<emergency rollback steps, and when schema blocks them>`.
