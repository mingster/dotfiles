---
name: issue-regroup
description: "Scan and regroup open backlog issues for zero-pause worker execution using script/issue-regroup.py (no-prose executable steps, blast-radius real-code test discovery, architect single-owner lane rules, and verify-this Baseline vs Treatment scorecard). Use with /issue-regroup or during backlog sweeps."
---

# Issue Regroup

Optimize open `needs-triage` and `ready-for-agent` issues so workers execute in parallel without hot-file collisions, mixed-lane splits, or mid-build scope widens. Follow `no-prose`, `blast-radius`, `architect`, and `verify-this` (do not restate analyzer rules here; `script/issue-regroup.py` is the single owner).

## When To Use

- Owner or coordinator invokes `/issue-regroup`.
- During `architect-pm` backlog sweeps (`backlog-refill-brief.md` or hourly `board-sweep`).
- When serial hot-file collision chains (`overlap_held`) or mid-build scope widens spike.

## Workflow

1. **Capture baseline snapshot** in `~/.cache/agent-team/tmp/`:

```bash
mkdir -p ~/.cache/agent-team/tmp
gh issue list --repo <owner/name> --state open --limit 200 \
  --json number,title,body,labels,state > ~/.cache/agent-team/tmp/regroup-before.json
```

2. **Run deterministic analyzer** (read-only; runs real-code `blast-radius` co-located and `git grep` test discovery against `--repo-root`):

```bash
python3 ~/dotfiles/script/issue-regroup.py \
  --input ~/.cache/agent-team/tmp/regroup-before.json \
  --repo-root <repo-root> --json
```

Omit `--json` for the compact table. Never invent test paths by hand; use the concrete paths discovered in `--repo-root`.

3. **Apply approved actions** (never auto-mutate inside the script):
   - **`MERGE`**: fold absorbed issue(s) into `keep` (same risk lane, same platform, shared core file, combined non-test files `<= 6`, never `P0`). Preserve every `Sales reviewed:` copy table, `UX reviewed:` / `UI-MOCKUP: PASS` approval, `Cause:`, and `Evidence:` line. Close each absorbed issue with `--reason "not planned"` and a cross-link comment naming `keep` (R8 forbids closing completed without a merged PR).
   - **`SPLIT`**: split mixed-risk (`owner-gated`, `money-path`, `standard`), cross-platform (`web`, `ios`, `android`, `ops`), or oversized (`> 8` non-test files) issues along `suggested_slices` (`<= 6` non-test files per slice). Create new slices with `gh issue create --label needs-triage`, cross-link, and narrow or close the parent.
   - **`PREFILL`**: replace vague test placeholders (`Matching unit tests`, bare `ux-invariants/` or `tests/` folders) with the concrete `missing_tests` paths from Step 2, and fill `missing_headers`.

4. **Validate every edited issue** before promoting:

```bash
bash ~/dotfiles/script/brief-lint.sh --issue-body --labels "<csv>" <body-file> <repo-root>
bash ~/dotfiles/script/issue-label-gate.sh --apply --repo <owner/name> --issue <N> --add-label ready-for-agent
```

5. **Measure treatment and emit `verify-this` scorecard**:

```bash
python3 ~/dotfiles/script/issue-regroup.py \
  --baseline ~/.cache/agent-team/tmp/regroup-before.json \
  --repo <owner/name> --repo-root <repo-root>
```

## Output

Report the exact `verify-this` verdict (`VERIFIED` or `NOT VERIFIED`) from Step 5:

```text
VERIFIED | NOT VERIFIED
Claim: Regrouping reduces hot-file collisions, mixed/oversized issues, and missing-test or brief-header pause risks without introducing regressions.

Evidence:
hot_file_collision_pairs: baseline=<n>, treatment=<n>, delta=<d>, threshold=<= baseline
split_candidates: baseline=<n>, treatment=<n>, delta=<d>, threshold=<= baseline
issues_with_test_gaps: baseline=<n>, treatment=<n>, delta=<d>, threshold=<= baseline
missing_discovered_tests: baseline=<n>, treatment=<n>, delta=<d>, threshold=<= baseline
issues_with_missing_headers: baseline=<n>, treatment=<n>, delta=<d>, threshold=<= baseline

Actions applied:
- MERGE: <kept <- absorbed>
- SPLIT: <parent -> slices>
- PREFILL: <issue numbers>
```

Do not soften a `NOT VERIFIED` result; report unchanged or regressed metrics directly.
