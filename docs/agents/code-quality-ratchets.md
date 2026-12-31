# Per Repo Code Quality and Performance Ratchets

`script/check-code-quality.py` (stdlib Python 3 only) enforces monotonic high water mark ratchets across repositories (`dotfiles` and connected product repositories). It catches bad code patterns, design rot, runtime performance regressions, and execution speed slowdowns before they accumulate.

## Command Usage

```bash
python3 script/check-code-quality.py --repo-root . --report-only --json
python3 script/check-code-quality.py --repo-root . --ratchets .agents/quality-ratchets.json
python3 script/check-code-quality.py --repo-root . --timings-json timings.json --json
python3 script/check-code-quality.py --repo-root . --propose-tighten --json
```

| Flag | Purpose |
| --- | --- |
| `--repo-root <path>` | Git repository root to scan (defaults to `.`). |
| `--ratchets <path>` | Ratchet ceiling JSON path (defaults to `<repo-root>/.agents/quality-ratchets.json`). |
| `--timings-json <path>` | Optional JSON snapshot containing test, build, and route bundle timings. |
| `--json` | Emit structured JSON output to stdout. |
| `--report-only` | Exit `0` when the ratchet file is missing or when metrics exceed ceilings. Malformed JSON or invalid arguments still exit `2`. |
| `--propose-tighten` | Compute proposed ceilings whenever measured values beat existing ceilings by at least 15%. Never loosens any ceiling. |

## Tracked File Scope

The scanner runs `git ls-files -z` and inspects tracked `.ts`, `.tsx`, `.js`, `.py`, `.sh`, `.swift`, and `.kt` source files. Symlinks and missing files are skipped.

The following directories and filename patterns are excluded from both static pattern checks and design rot checks:

* Directories: `node_modules`, `vendor`, `dist`, `build`, `out`, `.next`, `generated`, `__generated__`, `coverage`, `.turbo`, `.venv`, `venv`, `target`, `Pods`, `DerivedData`, `__pycache__`, `test`, `tests`, `__tests__`, `__mocks__`, `fixtures`, `e2e`, `spec`, and `specs`.
* Filename patterns: `*.test.<ext>`, `*.spec.<ext>`, `*_test.<ext>`, `test_*.py`, `*.d.ts`, `*.generated.<ext>`, `*.gen.<ext>`, `*.pb.<ext>`, `*.min.js`, and `*.bundle.js`.

## Metrics and Routing

Each breaching finding includes the exact `metric` name, `baseline_ceiling`, `current_value`, `category`, `routing`, and up to 10 `offenders` (`file:line` locations with optional detail).

| Metric | Category | Routing | What It Detects |
| --- | --- | --- | --- |
| `console_log_count` | `bad_code_pattern` | `auto_file` | Non test `console.log(` calls in JS and TS code (comments and string literals ignored). |
| `empty_catch_count` | `bad_code_pattern` | `auto_file` | Silent `catch (...) {}`, `catch {}`, comment only catch blocks, and Python `except` handlers with only `pass`, `...`, or docstrings. |
| `suppression_debt_count` | `bad_code_pattern` | `auto_file` | Comment directives for `@ts-ignore`, `@ts-expect-error`, `eslint-disable`, `biome-ignore`, and `shellcheck disable`. |
| `unbounded_find_many_count` | `bad_code_pattern` | `auto_file` | `.findMany(` calls lacking a top level `take:` or `cursor:` key (nested relation `take:` keys do not satisfy the top level bound). |
| `loop_await_query_count` | `bad_code_pattern` | `auto_file` | `for`, `while`, `.map(`, or Python comprehension blocks containing awaited DB or Prisma queries (N+1 indicator). |
| `god_files_gt_600` | `design_rot` | `auto_file` | Tracked source files exceeding 600 lines. |
| `god_functions_gt_120` | `design_rot` | `digest_only` | Functions or methods exceeding 120 lines across Python, JS, TS, Shell, Swift, and Kotlin. Also emitted under `design_advisories` with affected file counts. |
| `slowest_test_file_seconds` | `runtime_speed` | `auto_file` | Slowest single test file duration in seconds (from `--timings-json`). |
| `test_suite_p95_seconds` | `runtime_speed` | `auto_file` | Nearest rank p95 test file duration in seconds (from `--timings-json`). |
| `build_duration_seconds` | `runtime_speed` | `auto_file` | Build duration in seconds (from `--timings-json`). |
| `max_route_bundle_kb` | `runtime_speed` | `auto_file` | Largest route bundle size in kilobytes (from `--timings-json`). |

## Ratchet File Format

`.agents/quality-ratchets.json` holds the repository ceilings. Unknown metric names, negative numbers, booleans, unsupported `schema_version` values, and non integer values for count metrics fail closed with exit code `2`.

```json
{
  "schema_version": 1,
  "ceilings": {
    "console_log_count": 0,
    "empty_catch_count": 0,
    "suppression_debt_count": 0,
    "unbounded_find_many_count": 0,
    "loop_await_query_count": 0,
    "god_files_gt_600": 0,
    "god_functions_gt_120": 0,
    "slowest_test_file_seconds": 60.0,
    "test_suite_p95_seconds": 180.0,
    "build_duration_seconds": 120.0,
    "max_route_bundle_kb": 250.0
  }
}
```

## Optional Timings Snapshot Format

When `--timings-json` is omitted, the four timing metrics report `NOT_MEASURED` and never trigger false breaches. When provided, the snapshot may supply direct values, per test file entries, and per route bundle entries. Missing `slowest_test_file_seconds`, `test_suite_p95_seconds`, and `max_route_bundle_kb` are derived automatically from `test_files` and `routes`.

```json
{
  "test_files": [
    { "path": "tests/slow.test.ts", "seconds": 18.4 }
  ],
  "build_duration_seconds": 42.5,
  "build_label": "next build",
  "routes": {
    "/checkout": 180.2
  }
}
```

Both arrays of objects (`[{"path": "...", "seconds": 1.0}]` or `[{"route": "/", "bundle_kb": 120.0}]`) and object maps (`{"path": 1.0}` or `{"/": 120.0}`) are accepted. Negative, boolean, or non finite numbers fail closed with exit code `2`.

## Exit Codes

* `0`: Every measured metric is less than or equal to its ceiling, or `--report-only` was passed with a valid (or missing) ratchet file.
* `1`: At least one measured metric exceeded its ceiling in enforce mode.
* `2`: Usage error, non git repository, missing ratchet file in enforce mode, malformed ratchet JSON, or invalid timings JSON.

## Monotonic Tightening Workflow

Pass `--propose-tighten` to compute `proposed_ceilings` and a `tightened` list in JSON output (and a summary section in human output). Any measured metric that beats its existing ceiling by at least 15% lowers to the measured value (rounded to two decimals for floating point metrics). Metrics that improved by less than 15%, metrics at `0`, unmeasured timing metrics, and breaching metrics keep their existing ceilings so no ceiling ever moves upward.

Per owner decision 2026.12.31 (`#3405`), `monotonic_guard` was removed from `script/lib/protected-paths.sh`. Updates to ratchet files (`.agents/ratchets.json` and `.agents/quality-ratchets.json`) merge under standard green Checks, cross family `Review: PASS`, and `Verdict: PASS` without an `Owner-approved:` trailer, while `owner_only_path` continues protecting hooks, settings, `bin/owner-approve.sh`, `*.rules`, `script/lib/protected-paths.sh`, and `script/agent-hooks/guard.sh`.
