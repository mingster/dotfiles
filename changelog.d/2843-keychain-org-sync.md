## usage-gate: Keychain first on macOS, org-aware peer fallback and account mismatch detection

`script/usage-gate.py` now reads Claude credentials from the macOS Keychain before
falling back to `~/.claude/.credentials.json`, matching Claude Code's own lookup order.

A new `org_uuid` field (from `~/.claude.json`) is stored alongside the rate-limit cache.
When a remote host's SSH refresh fails or returns a non-authoritative reading, the gate
uses the freshest same-org peer cache instead of returning `unknown`. A remote reading
carried over from its last good one still counts when no peer is fresh. When a good reading
disagrees with a same-org peer on `resets_at` by more than one hour, the reading is
flagged `account_mismatch: true` and blocked from publishing.

A new `script/check-fleet-agents.py` script probes every `host_caps` host for Claude
usage-gate health and `agy` sign-in status at most every 30 minutes, and publishes this
host's fresh reading to a stale same-org host. It is wired into `fleet-watch.py` as a new
`claude_health_probe` phase that emits coordinator notices on an account mismatch or a
Claude check that fails or returns `unknown`. Missing `agy` sign-ins keep their own notice.
