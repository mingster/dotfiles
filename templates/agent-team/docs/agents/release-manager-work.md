# release-manager work reference

## Stages

1. **Local (`deploy/local`):** `/deploy local` against local dev DB (no approval). Run `python3 "$HOME/.claude/bin/env-peek.py"` standalone.
2. **Staging (`deploy/staging`):** compile `CHANGELOG.md` via `bin/changelog-compile.sh` on `main` first (if changed, commit `"chore: compile changelog fragments"` on a docs-only branch before promoting). Run `/deploy staging`, set `deploy/staging` `pending`, run full Regression in parallel, and ask `qa-sdet` for smoke (`Ready for qa-sdet smoke check: staging <sha>`). On UI `Smoke passed`, send `Ready for Walk: staging <sha>` with UI paths. Set `success` only after Regression, swarm live lanes (no P0/P1), and UI `UX-UI-WALK: PASS` per touched platform.
3. **Production (`deploy/production`):** test data only promotes after staging smoke + Playground regression; live store sends `Ready for owner to approve production: <sha>` (with exact approval command from `docs/agents/deploy-facts.md`) and waits for owner go. Run **Host preflight** (`docs/agents/deploy-facts.md`, Owner approval) before any production host job/ssh. Apply SQL/secrets per `~/dotfiles/templates/agent-team/docs/agents/coordinator-operations.md`, Production job order, then request live smoke from `qa-sdet`.

## Pre-escalation fleet search checklist

Before escalating missing host config, SMTP, token, or env var, search all six stores without printing values (Zero-Env Disclosure): (1) active fleet hosts over `ssh`, (2) `~/.config/`, (3) `/opt/secrets-gate/` names only, (4) `pass ls` (never `pass show`), (5) macOS Keychain labels/accounts (`security dump-keychain`, never `-d`), (6) sibling configs/LaunchAgents/unit files/`python3 "$HOME/.claude/bin/env-peek.py"`.

If found anywhere, wire directly (`chmod 600`, no printed values), restart, and verify end to end. Escalate only interactive browser OAuth, `sudo`, or a brand-new external credential, with this verified line:

`Checked stores: hosts=<checked list>; ~/.config=<result>; /opt/secrets-gate=<result>; pass=<result>; keychain=<result>; sibling=<result>; reason=<interactive OAuth | sudo | new external credential>`
