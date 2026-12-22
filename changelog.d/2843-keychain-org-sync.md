## usage-gate: Keychain first on macOS, org-aware peer fallback and account mismatch detection

`script/usage-gate.py` now reads Claude credentials from the macOS Keychain before
falling back to `~/.claude/.credentials.json`, matching Claude Code's own lookup order.

A new `org_uuid` field (from `~/.claude.json`) is stored alongside the rate-limit cache.
When a remote host's SSH refresh fails or returns a non-authoritative reading, the gate
looks for a fresh same-org peer cache instead of returning `unknown`. When a good reading
disagrees with a same-org peer on `resets_at` by more than one hour, the reading is
flagged `account_mismatch: true` and blocked from publishing.

A new `script/check-fleet-agents.py` script probes every `host_caps` host for Claude
usage-gate health and `agy` sign-in status at most every 30 minutes. It is wired into
`fleet-watch.py` as a new `claude_health_probe` phase that emits coordinator notices on
account mismatch or missing sign-in.
