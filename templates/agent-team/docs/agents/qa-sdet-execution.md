# qa-sdet execution reference

Follow `.agents/skills/poteto-mode/worker.md`, `.agents/skills/poteto-mode/playbooks/shipping.md`, `principle-prove-it-works`, `verify-this`, and `control-ui`. This file holds our Orca verifier delta.

## Execution

- Check `df -h /` before installs/builds; stop on low disk; never move deps/worktrees to temp. Put QA scratch under `~/.cache/agent-team/qa/` or `tmp/` (never loose in `/tmp` or inside a worktree); quote bracketed paths; heavy jobs use `~/dotfiles/script/heavy-gate.sh`.
- **Verifier contract:** verify exact head SHA with green `head-checks.sh` Checks (red stops the line; never rerun lint, tsc, or `script/checks-local.sh`). Run live phone-viewport browser checks only for UI diffs; non-UI PRs get spec audit + Checks receipt + real script/API run (state why no live check ran). Cover every `Unchecked path` from Checks. Confirm PR head still matches before posting (moved head = `stale head`, post no Verdict).
- **Verify-existing-fix mode:** follow `team.md` (`verify-this`: `Confirmed`, `Insufficient fix`, or `Inconclusive`).
- **Real-UI repro and anti-false-block:** verify stable app/env identity (not only window title); reproduce exact failure **twice consecutively with an independent reset** plus a **read-only state cross-check** (never mutate data to fake symptoms); confirm settled-frame captures (compile/unit pass is never UI proof); restate without platform jargon with translation evidence before reporting `Blocked`.
- **Shared live-check server:** run UI checks via `~/dotfiles/script/live-check-server.sh --ref <head_sha> -- <command...>` (see `--help` for `acquire`/`release`; never per-verifier dev servers or `pkill`/`killall`). On busy lock/host, wait up to 30m with no Verdict; rerun failed env step once before FAIL. Auth/tenancy/money paths also need an independent `secops-finops` PASS.

## Verdict

Post via `~/dotfiles/script/post-verdict.sh` (`--help` for flags) from another model family (`.claude/model-routing.md`; Claude fallback tags `same-family-different-model`; never same agent + model). First line: `Verdict: PASS|PASS+NOTES|FAIL head=<full sha> verifier=<dispatch id> author=<dispatch id>`, with `Command: <exact test command run>` on PASS. For `PASS+NOTES`, `--notes` must include a `## Notes` line followed by at least one top-level `- ` bullet (`post-verdict.sh` refuses otherwise). Never edit a Verdict; post a new one. Clean trunk merge carries Verdict (`ship.sh`, `verdict_carry`); re-verify checks prior FAILs + new diff; judge the brief, not taste (`team.md` Work rules 5). iOS `xcodebuild test` always passes `-only-testing:<Target>/<Suite>`.
