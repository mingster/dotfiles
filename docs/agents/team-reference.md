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

## Same family Verdict tag

`script/ship.sh` refuses a qa Verdict from the builder's own model family unless the Verdict is tagged. The tag counts in three places only:

- `Tag: same-family-different-model` on its own line (with `post-verdict.sh`, put it on its own line in `--notes`). Prefer this form.
- `same-family-different-model` alone on its own line. Spaces around it are fine.
- `same-family-different-model` as the last word of the first `Verdict:` line.

A mention inside a sentence, such as "not tagged same-family-different-model", does not count.

## Allowed files paths

List each path under `## Allowed files` on its own line. `script/brief-lint.sh` refuses shell brace expansion there (`locales/{tw,en,jp}/translation.json`, `part{1..3}.md`), because `script/check-issue-overlap.sh` splits entries on commas and would compare broken fragments. Route segments such as `[storeId]` and `(dashboard)` pass.

## Single-quoted `gh --jq` braces in `guard-bash.py`

In `templates/agent-team/.claude/hooks/guard-bash.py`, `check_secrets_dir_by_variable` masks `{` and `}` inside standalone single-quoted `gh ... --jq` filter values (both `--jq '...'` and `--jq='...'`) before dropping quotes. Normal command substitutions such as `$(git rev-parse HEAD)`, parentheses inside single-quoted `--jq` filters, and plain `$SHA` arguments before `--jq` are allowed. The scanner fails closed and returns the command unchanged on any unquoted `#` anywhere in the command (it never models Bash comment-start boundaries), as well as on backslashes, backticks, carriage returns, unquoted heredocs (`<<`), process substitutions (`<(`, `>(`), `[[`, any bare unquoted `(` not directly preceded by `$` (covering function definitions such as `gh()` and `gh () (...)`, subshells, and nested bare `(` inside `$(...)`), any `)` without an open `$(`, the prefixes `${`, `$'`, `$"`, `$[`, `$((`, and `((`, the words `case`, `esac`, `{`, `}`, `export`, `declare`, `typeset`, `readonly`, `local`, and `builtin` anywhere as a word, unquoted `PATH=` or `PATH+=` assignments anywhere, the command-position words `alias`, `shopt`, `function`, `coproc`, `eval`, `source`, and `.` or any `$` in the command word, and unbalanced quotes or parentheses. It skips masking on `GH_RUNS_PROGRAMS` subcommands and glued `--jq` quotes. Unquoted shell brace expansion targeting a protected path remains denied.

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

### Muggle on another host

`script/worker-startup.sh --title '#<issue>|muggle' --worktree-path <folder> --on <host>` starts a `muggle` on the host that runs the simulator (the other flags are in `templates/agent-team/docs/agents/elon-dispatch.md`, Walk and Audit dispatch). `<host>` must be both the paired Orca environment name and the ssh name, and ssh must sign in without a prompt.

1. **Check over ssh.** The folder must already exist on that host, as an absolute path outside every git repo. The host must have `~/.claude/agents/muggle.md` and `~/.claude/hooks/guard-bash.py`.
2. **Hook entry.** The start writes the folder's `.claude/settings.json` there, with that host's own paths, then tries the hook. It must deny a search outside the folder and allow one inside it, or the start stops. The usual cause is no `python3` or an old `guard-bash.py`. Pull `~/dotfiles` on that host and start again.
3. **Start.** The folder is added to that host's Orca, and the worker starts in it.

Any failed or unclear step refuses the start. The muggle rules are the same on every host.

**Dark Mode and screenshots.** On the simulator's host a muggle may run:

- `xcrun simctl ui <device> appearance dark` and `xcrun simctl ui <device> appearance light`. Every other `simctl ui` setting, flag or extra word is denied.
- `xcrun simctl io <device> screenshot <file>`, with the file inside its folder.
- `orca emulator screenshot <file>`, with the file inside its folder. The hook allows it, but Orca has no such command as of December 2026, so use `xcrun simctl io` until it does.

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
