# Issue creation guide

`Type: build` issues must list exact, literal test file paths in `## Allowed files` (no vague placeholders such as `Matching unit tests` or `related tests`, no bare test directories such as `__tests__/` or `ux-invariants/`, and no mismatched `ux-<other-issue>-*.spec.ts` names).

For every existing source file in `## Allowed files`, list its direct co-located test files (`__tests__/<basename>.test.*`, sibling `<basename>.test.*`, `test_<basename>.py`, or `<basename>.test.sh`), or explicitly name any skipped test file under `## Out of scope`.

Enforced by `~/dotfiles/script/brief-lint.sh` (which gates `script/issue-label-gate.sh` and `script/worker-startup.sh`).
