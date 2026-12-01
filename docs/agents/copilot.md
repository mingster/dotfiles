# Copilot CLI as a cross family reviewer and verifier

GitHub Copilot CLI is the fourth provider (owner 2026-12-01, #2237). It reviews and verifies. It is never a builder until the owner says so. `worker-startup.sh` and `start-remote-worker.sh` start `--agent copilot` only under a `qa-sdet` or `reviewer` title and refuse anything else, including a start with no title or with any title naming another role.

## Where it runs

Every fleet host that has the CLI and a login. `setup-copilot.sh` (called from `install.sh`) installs it with `brew install --cask copilot-cli` when missing and applies `ide/copilot/settings.json` to `~/.copilot/settings.json`. It never touches `~/.copilot/config.json`, which holds the login. The owner runs `copilot login` once per host.

## Models

`usage-gate.config.json` `copilot.models` lists the reviewer models in order: `gpt-6-luna` (family gpt), then `gpt-5.6-luna`. The family comes from the model id (`gpt-*` gpt, `mai-*` mai, `kimi-*` kimi, `gemini-*` gemini, `claude-*` claude), so a Claude model never counts as cross family for a Claude author. `copilot -p ... --model auto` is never used, because auto can pick a Claude model.

Which models a host can use depends on its login. Read the list with `copilot config model not-a-model`. On the free plan every explicit model failed with `Model "<id>" is not available` and auto resolved to `mai-code-2-flash` in 5 of 5 runs. On Pro (2026-12-01) `gpt-6-luna` and `gpt-5.6-luna` work; `gpt-6.2-sol`, `gpt-5.3-codex` and `gemini-4-*` are still not offered, which may need a fresh `copilot login` (an owner step).

## Picks

`usage-gate.py pick --role reviewer|qa-sdet` appends one copilot entry per configured model after Grok. The verifier table lists the copilot families last for every builder family, so Antigravity, then Grok, then Copilot. A host without the CLI is blocked. There is no usage API: an out of credit reply blocks Copilot for one hour (`usage-gate.py exhausted --provider copilot`), and a `Model "<id>" is not available` reply blocks only that model. The block file (`~/.claude/state/usage-gate/copilot-blocked.json`) fails closed: missing means no block, but one that exists and cannot be read or parsed blocks Copilot. The next out of credit or not available reply rewrites it as a valid one hour block.

## Cold review

`pr-review.sh` runs `copilot -p <prompt> -s --no-ask-user --model <id> --allow-tool=read --deny-tool=shell --deny-tool=write`. It reads, nothing else; it never gets `--allow-all`. A reply with no verdict goes to `usage-gate.py exhausted`, which blocks the pool and re-picks once.

## Team settings (`ide/copilot/settings.json`)

- `banner: never`: no animated banner in unattended runs.
- `autoUpdate: false`: fleet pull upgrades all hosts together.
- `beep: false` and `notifications: false`: no attention requests nobody answers.
- `model: gpt-6-luna`: the default model is the non Claude reviewer model.
- `autoTier: intelligence`: any run that does fall back to auto takes the strongest routing profile.
