# Agent team reference

Index only. Open just the doc your task needs.

| Doc | Read when |
| --- | --- |
| [Pipeline gates](pipeline-gates.md) | PR checks, reviews, Verdicts, `ship.sh`, protected paths, owner gates, lifecycle, roles, builder gates, blocked scripts |
| [Fleet operations](fleet-operations.md) | `fleet-watch`, work orders, host placement, `heavy-gate`, stalls, `worker-startup`, remote hosts, setup and adoption, team tools |
| [Memory and audit](memory-and-audit.md) | Notes and memory, skills, targets and metrics, `team-audit`, wrap-up, weekly maintenance |

Size lanes and Redesign rules: [team.md](../../templates/agent-team/docs/agents/team.md).

## Mandatory PR body gate (before `gh pr create`)

Every builder must run `bash ~/dotfiles/script/check-pr-body.sh --branch "$(git branch --show-current)" <body file>` before `gh pr create` and fix any refusal until it exits 0. Missing sections cause `script/pr-body-gate.py` and `fleet-watch` to block cold reviews.

Required PR body sections:
- `Closes #<n>` (matching `<user>/issue-<N>` when on an issue branch)
- `## Self-check` with command and output (one list entry per acceptance box)
- `Builder: agent=<provider> model=<model>` (provider `claude`, `antigravity`, `grok`, or `cursor`, never a role or host)
- `Readers:` when exporting or modifying symbols (callers with a test path or `because`/`reason`, no blank lines inside)
- `Perf:` (checklist result or `Perf: n/a: <reason>`)
- `Mobile parity:` for Store Admin repos (`paired #<n>`, `deferred #<n>`, or `web-only (<reason>)`)

## Team guideline

Goal, principles, lifecycle, roles, user decisions and review: [Pipeline gates](pipeline-gates.md#team-guideline). Targets: [Memory and audit](memory-and-audit.md#targets).

## Team tools

[Team tools](fleet-operations.md#team-tools).

## Agent team setup

[Agent team setup](fleet-operations.md#agent-team-setup).

### Fleet readiness

[Fleet readiness](fleet-operations.md#fleet-readiness).
