# Copilot CLI as a reviewer and verifier

GitHub Copilot CLI is a reviewer and verifier for the gpt family (owner 2026-12-01, #2237). It is never a builder. Read this before changing where Copilot runs, which models it uses, or how its blocks work.

## One decision point

`usage-gate.py` decides every Copilot start in `copilot_result`. Anything it cannot read or check means blocked (`check` exit 3, with the reason). Copilot is allowed only when all of these hold:

- The role is `reviewer` or `qa-sdet`. It comes from `--role`, or from a `#<issue>|<role>` title (`--title`). No role is a refusal.
- The host is in `copilot_hosts` of the fleet pull config (the same file `worker-startup.sh` reads: `FLEET_PULL_CONFIG`, then `~/agent-state/fleet-pull.json`). Names compare in lower case. A missing key or an unreadable file is a refusal. miniu is not listed.
- The model is in `usage-gate.config.json` `copilot.models` (`gpt-6-luna`, then `gpt-5.6-luna`).
- No live block in `~/.claude/state/usage-gate/copilot-blocked.json`. A missing file is no block. A file that exists but cannot be read, is not `{until, models}` (both keys present), or holds a time that is not a finite number or is out of range is a refusal.

## Callers

- `pick --role reviewer|qa-sdet` adds one Copilot entry per model after Grok. Builder roles never get one. The verifier table lists gpt last for every author family.
- `worker-startup.sh` passes the title and the target host to `check --provider copilot`, so a builder title or no title is refused (exit 3).
- `start-remote-worker.sh --agent copilot` reads the title from `--title` or `--task-title` and the host from `--on`. A Copilot refusal exits 2.
- `pr-review.sh` checks the gate, then runs `copilot -p <prompt> -s --no-ask-user --no-color --model <id> --allow-tool=read --deny-tool=shell --deny-tool=write`. It reads, nothing else.

## Blocks

There is no usage API. When a review reply has no `Review:` line, `pr-review.sh` sends it to `usage-gate.py exhausted --provider copilot --model <id>`:

- Exit 0: an out of credit or rate limit reply blocks Copilot for one hour, or `Model "<id>" is not available` blocks that model. The review re-picks once.
- Exit 5: not an exhaustion. The review keeps its own status.
- Any other exit: the block could not be recorded. The review stops with `copilot blocked:` and the reason.

## Install and settings

`setup-copilot.sh` (called from `install.sh`) installs the CLI with `brew install --cask copilot-cli` when missing and exits 1 when that fails. It merges `ide/copilot/settings.json` into `~/.copilot/settings.json` (team keys win, other keys stay) and never touches `~/.copilot/config.json`, which holds the login. The owner runs `copilot login` once per host.

- `banner: never`, `beep: false`, `notifications: false`: nothing waits on a person in unattended runs.
- `autoUpdate: false`: the fleet upgrades all hosts together.
- `model: gpt-6-luna`: the default is the reviewer model. `--model auto` is never used, because auto can pick a Claude model.
- `autoTier: intelligence`: a run that falls back to auto takes the strongest profile.

## Folder trust

Copilot asks "Do you trust the files in this folder?" in a new worktree, and agents never answer it. Before an `--agent copilot` start, `worker-startup.sh` runs `script/copilot-trust.sh <worktree>` on the execution host (over an Orca terminal for `--on ENV`, which needs `~/dotfiles` there). It adds only that worktree path to `trustedFolders` in `~/.copilot/config.json` (`COPILOT_HOME` overrides the folder), keeps every other key and the leading `//` comment lines, writes under `config.json.trusted-folders.lock`, and never prints token fields. A failed write stops the start. The path is not removed when the worker is released. Test: `script/copilot-trust.test.sh`.

## Pasted brief not submitted

Copilot shows a long pasted brief as `[Paste #N - M lines]` in its input box and waits for Enter. After an `--agent copilot` start (fresh and `--retry-of`), `worker-startup.sh` reads the worker screen up to `WORKER_STARTUP_COPILOT_POLLS` times (default 6), `WORKER_STARTUP_COPILOT_WAIT` seconds apart (default 5), and acts on one state per read. `copilot_screen_state` in `script/lib/copilot-screen.sh` names the state from `orca terminal read --screen --json` (rows in `.result.terminal.tail`). The first match wins:

| State | Detected by | Keys sent |
|-------|-------------|-----------|
| `read-failed` | the read fails or has no screen text | none, poll again |
| `trust` | a folder trust question anywhere on the screen | none, never |
| `question` | a permission or choice menu anywhere on the screen (`Requested action`, `Copilot needs information`, `enter to select`) | none, never |
| `pending` | the paste marker inside the input box | Enter; once more on a later read; none after two |
| `working` | `Working` or `Thinking` in the footer, no marker in the input box | none |
| `other` | anything else, including a marker outside the input box (old history) | none, poll again |

The input box starts at the last row beginning `╻▄` and ends at the last row beginning `╹▀`; the footer is the rows below it (rules taken from captures on niteking, copilot 1.0.118, `--model gpt-6-luna`, in `script/tests/fixtures/copilot-screen/`). The box grows with typed text, so it has no fixed height. A failed Enter send does not count as sent.

Each call ends with one stderr line, so a person or a script can grep `copilot-submit:`:

| Line | Meaning |
|------|---------|
| `running terminal=<h>` | Copilot was already working, no Enter needed |
| `submitted terminal=<h> enters=<n>` | Enter was sent and Copilot started |
| `trust terminal=<h>; not answered (#2279)` | the trust question is showing |
| `question terminal=<h>; not answered` | a permission menu is showing |
| `stuck terminal=<h> enters=2; press Enter in the worker` | two Enters did not submit it |
| `unconfirmed terminal=<h> enters=<n>; check the worker` | Enter was sent but the polls ran out first |
| `unreadable terminal=<h or ->; press Enter if the brief sits unsent` | no handle, or every read failed |
| `send-failed terminal=<h>; Enter could not be sent, press it in the worker` | every Enter send failed |
| `unknown terminal=<h>; no paste and no work seen` | the screen never showed a marker or work |

The script still exits 0 for every line, because the dispatch exists and a non zero exit would make fleet-watch start a duplicate. Tests: `script/tests/worker-startup-copilot.test.sh` (classifier table and one case per line), `script/tests/worker-startup.test.sh` (fresh start).
