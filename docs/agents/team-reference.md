# Agent team reference

Index only. Open just the doc your task needs.

| Doc | Read when |
| --- | --- |
| [Pipeline gates](pipeline-gates.md) | PR checks, reviews, Verdicts, `ship.sh`, protected paths, owner gates, lifecycle, the Gate, Walk and Audit testing flowchart, roles, builder gates, blocked scripts |
| [Fleet operations](fleet-operations.md) | `fleet-watch`, work orders, host placement, `heavy-gate`, stalls, `worker-startup`, remote hosts, setup and adoption, team tools |
| [Agent team architecture](agent-team-architecture.md) | The ten roles in full, decision boundaries, providers, host placement |
| [SDLC skill map](sdlc-skill-map.md) and [Skills inventory](skills-inventory.md) | Which role runs which skill at each stage, and where each skill lives |
| [Coordinator operations](coordinator-operations.md), [Fleet watch](fleet-watch.md) and [Orca automations](orca-automations.md) | Remote starts, failover, the 5 minute pass, scheduled jobs |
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
- `Mobile parity:` for repos whose admin app also ships on mobile (`paired #<n>`, `deferred #<n>`, or `web-only (<reason>)`)

## The ten roles

| Role | Job in one line |
| --- | --- |
| `elon` | The coordinator: the owner's only contact, priorities and dispatch |
| `architect-pm` | Intake, the design document, tickets and triage. Always on another model family than `elon` |
| `fullstack-dev` | Builds one unit with its own tests and owns its PR to the merge |
| `qa-sdet` | The verifier Verdict, the Gate scripts, staging the Walk and its verdict |
| `secops-finops` | Money, sign-in and permission reviews, weekly reconciliation |
| `release-manager` | Staging on schedule, production through its gate |
| `ux-uat` | UI mockups and design review before the build. Walks no live screen |
| `muggle` | The code-blind walker for the Walk and the Audit |
| `sales-marketing` | Positioning, public pricing and marketing copy, store listings (always-on `bot:sales-agent`) |
| `support-csm` | Ticket triage and reply drafts the owner approves |

Role files: `templates/agent-team/.claude/agents/`. Testing process: [Gate, Walk, Audit](pipeline-gates.md#testing-process-gate-walk-audit).

## Team guideline

Goal, principles, lifecycle, roles, user decisions and review: [Pipeline gates](pipeline-gates.md#team-guideline). Targets: [Memory and audit](memory-and-audit.md#targets).

## Team tools

[Team tools](fleet-operations.md#team-tools).

## Agent team setup

[Agent team setup](fleet-operations.md#agent-team-setup).

### Head checks receipt

A `script/head-checks.sh` receipt over 20,000 characters is cut. It keeps each failing `Result:` with its duration and the test counts first, then the failing step's error lines and its `Failing tests:` list with the 25 lines before it (or before the `Result:` when there is no list). Passing steps, durations and `Selected:` files fill what is left. The `Full log:` line names the uncut log on the runner host.

### Fleet readiness

[Fleet readiness](fleet-operations.md#fleet-readiness).
