# Coordinator mistakes and their checks

All 14 automated coordinator checks (`M1` to `M8`, `W1` to `W5`, `H1`) live in `~/dotfiles/script/elon-tick.py` (invoked via `~/dotfiles/script/elon-tick.sh --run <run_id>`), with contract coverage enforced by `script/tests/elon-tick.test.sh`. Do not duplicate the check table here (`principle-encode-lessons-in-structure`).

**Rule:** every new coordinator mistake adds a check to `script/elon-tick.py` and a fake `gh`/`orca` test case to `script/tests/elon-tick.test.sh` in the same PR.

## Relay gate for RM config and credential asks (not yet in elon-tick.py)

Never relay any `release-manager` config, SMTP, token, or credential ask to the owner without a verified `Checked stores:` proof line covering all fleet hosts, `~/.config/`, `/opt/secrets-gate/`, `pass`, macOS Keychain item names, and sibling service configs (`templates/agent-team/docs/agents/release-manager-work.md`). Bounce missing or incomplete asks back to `release-manager` immediately.
