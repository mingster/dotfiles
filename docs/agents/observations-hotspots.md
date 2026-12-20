# Observation Promotion and Structural Hot Spots

`script/check-observations-hotspots.py` implements two offline testable modes for recurring agent mistakes and weekly structural health checks.

## Observation promotion

`--promote-observations` reads `--tsv <path>` (default `~/agent-state/team-observations.tsv`, six tab separated columns: `date`, `finding`, `evidence`, `count`, `fix_ticket`, `status`). It selects open rows with `count >= 2` and an empty or `-` `fix_ticket`.

Default mode is `--dry-run`. It prints planned `/correct` issue payloads without calling `gh` or modifying the TSV or state file.

Pass `--apply` to create deduplicated `ready-for-agent` issues through `--gh-bin` (default `gh`) under the shared auto file policy in `${TEAM_AUDIT_AUTO_FILE_STATE:-$HOME/.claude/state/team-audit-auto-file.json}`:

1. Rate caps: at most 2 new issues per 24h, 5 per 7d, and `--max-per-run` (default 2).
2. Deduplication: skips exact fingerprint matches already open in state or on GitHub.
3. Cooldown: enforces a 24h post close cooldown per fingerprint.
4. Circuit breaker: trips on the 3rd breach in 14 days, stopping `ready-for-agent` filing and escalating with `needs-elon` and `owner`.

When an issue is created, the script atomically writes `#<number>` back into column 5 (`fix_ticket`) of that row while preserving headers, blank lines, malformed rows, extra columns, and line endings.

```bash
# Preview planned /correct issues (no writes, no gh calls)
python3 script/check-observations-hotspots.py --promote-observations

# Create up to 2 deduplicated issues and update column 5 atomically
python3 script/check-observations-hotspots.py \
  --promote-observations --apply --max-per-run 2
```

## Structural hot spot scan

`--scan-hotspots --repo-root <path>` scans tracked source and script files (`git ls-files`, falling back to a directory walk outside git) for giant files over 600 lines. It skips excluded directories (such as `node_modules`, `vendor`, `dist`, `generated`, `_outdated`), lockfiles, generated artifacts, binaries, and documentation files.

Pass `--test-timings <json>` to include test runtime outliers over 90 seconds. Results are sorted deterministically by severity (`P1` before `P2`), ratio over threshold, kind, and target, then capped at 2 items per week. Every finding is marked `digest_only` and never auto filed as `ready-for-agent`.

```bash
# Scan tracked files and emit at most 2 digest_only findings
python3 script/check-observations-hotspots.py \
  --scan-hotspots --repo-root . --json
```

## Tests and exit codes

Offline tests live in `script/tests/test_check_observations_hotspots.py`. Run:

```bash
python3 -m unittest script/tests/test_check_observations_hotspots.py
```

Exit codes: `0` on completion (including dry run, policy skips, and digest only findings), `1` when one or more `gh` calls fail during `--apply`, and `2` on usage, missing file, or invalid JSON or timestamp errors.
