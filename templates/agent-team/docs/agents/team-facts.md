# Team facts

Project-owned facts read by generated team skills. Project differences from `~/dotfiles/templates/agent-team/docs/agents/team.md` go in `docs/agents/team-facts.md` only. Keep headings intact.

## Repository

* GitHub: `<owner>/{{PROJECT_NAME}}`, default branch `main`.
* PRs open in: `<owner>/{{PROJECT_NAME}}`.

## Worker start

* Extra `orca orchestration worker-start` flags: none.
* Shared role files live in `~/.claude/agents/<role>.md` on every host, not in the worktree (`AGENTS.md` lives in the worktree).

## Checks

* Fast (pre-PR): `<edited-file lint command>` and `<single test command> <file>`.
* App change: `<edited-file lint command>` and `<test command>` in `<app folder>`.
* Docs only: links, role/branch refs, `git diff --check`.

## Review

* Standards checklist: `<project rules beyond AGENTS.md>`.
* Extra verifiers: none.

## Changelog

* Fragments: `changelog.d/<issue>-<slug>.md` at repo root.

## Role facts

Keep `### <role>` headings so roles and `agent-team.sh` find them.

### sales-marketing

* Sales bot host: `<host running bot:sales-agent>`.
* Sales file server host: `<host serving ~/projects/{{PROJECT_NAME}}/fileServer/sales/>`.
* Read-only data access: `<read-only DB var/wrapper, order and subscription tables>`.

### secops-finops

* Read-only reconciliation access: `<read-only DB var/wrapper, ledger, order, and fee tables>`.

### support-csm

* Support thread reader and intake wrappers: `<wrapper commands, queue reader, intake/draft contracts>`.

## Terminal shortcut

* `team {{PROJECT_NAME}}`.
