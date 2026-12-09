## fix(heavy-gate): skip gh text-flag values in light-only host check

`light_only_refusal` in `script/heavy-gate.py` joined the full command
string before searching for heavy command patterns. A `gh pr create
--body "ran bunx tsc --noEmit"` call on a light-only host was refused
even though `tsc` appeared only in the PR body text, not as an executed
command.

The fix strips values of text flags (`--body`, `-b`, `--title`, `-t`,
etc.) from the string fed to `HEAVY_COMMAND.search` for `gh` commands.
The original full command still appears in the refusal message so the
reason stays readable. Two new test cases in `script/tests/heavy-gate.test.sh`
cover the allowed and gated paths.

Fixes #2408.
