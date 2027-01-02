#!/usr/bin/env bash
# Tests for script/brief-lint.sh: each missing part, a full brief passes, and the T8 brief passes.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
lint="$here/../brief-lint.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }

write_full_brief() {
  cat >"$1" <<'EOF'
Refs dotfiles#717

## Acceptance
- [ ] New script/brief-lint.sh <file> checks all required sections.

## Out of scope
Docs prose and unrelated scripts.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
timeout 300 bash script/tests/brief-lint.test.sh and bash script/checks-local.sh

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review against origin/main, then send worker_done.
EOF
}

# 1. Full brief with - [ ] item passes
write_full_brief "$tmp/full.md"
set +e
out=$(bash "$lint" "$tmp/full.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "full brief should exit 0 with no output (ec=$ec, out=$out)"; fi

# 2. Full brief with plain - item under Acceptance passes
cat >"$tmp/dash.md" <<'EOF'
Refs #42

## Acceptance
- Plain bullet item under acceptance.

## Out of scope
Nothing else.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
set +e
out=$(bash "$lint" "$tmp/dash.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "dash bullet brief should exit 0 (ec=$ec, out=$out)"; fi

# 3. Missing Refs
grep -v '^Refs ' "$tmp/full.md" >"$tmp/no-refs.md"
set +e
out=$(bash "$lint" "$tmp/no-refs.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: missing Refs" ]; then ok; else bad "missing Refs (ec=$ec, out=$out)"; fi

# 4. Missing Acceptance (no bullet item)
cat >"$tmp/no-acc-item.md" <<'EOF'
Refs dotfiles#717

## Acceptance
Prose without a list item.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
set +e
out=$(bash "$lint" "$tmp/no-acc-item.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: missing Acceptance" ]; then ok; else bad "missing Acceptance item (ec=$ec, out=$out)"; fi

# 5. Missing Out of scope (blank section)
cat >"$tmp/no-oos.md" <<'EOF'
Refs dotfiles#717

## Acceptance
- [ ] Checks pass.

## Out of scope

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
set +e
out=$(bash "$lint" "$tmp/no-oos.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: missing Out of scope" ]; then ok; else bad "missing Out of scope (ec=$ec, out=$out)"; fi

# 6. Missing Verify
cat >"$tmp/no-verify.md" <<'EOF'
Refs dotfiles#717

## Acceptance
- [ ] Checks pass.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
set +e
out=$(bash "$lint" "$tmp/no-verify.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: missing Verify" ]; then ok; else bad "missing Verify (ec=$ec, out=$out)"; fi

# 8. This T8 brief passes
cat >"$tmp/t8-brief.md" <<'EOF'
Refs dotfiles#717 (T8). Role: fullstack-dev. Repo: dotfiles, worktree from origin/main. LOCAL ONLY: no push, no PR, no Actions. Owner accepted T8 on 2026-11-08 (protected hook path included).

## Goal
No worker starts from an incomplete brief. Today worker-startup.sh only checks the spec file is non empty, and a direct `orca orchestration worker-start --spec-file` is not checked at all, so briefs miss requirements and every miss costs a new worker round.

## Acceptance
- [ ] New script/brief-lint.sh <file>: exits 0 only when the brief has all of: a line matching `Refs [A-Za-z0-9_./-]*#[0-9]+`; a `## Acceptance` heading followed by at least one `- [ ]` or `- ` item; `## Out of scope` with at least one non blank line; `## Verify` with at least one non blank line; `## Finish` with at least one non blank line. Otherwise exit 1 and print one line per missing part, `brief-lint: missing <part>`.
- [ ] script/worker-startup.sh runs brief-lint.sh on --spec before any start and dies with its output on failure.
- [ ] templates/agent-team/.claude/hooks/guard-bash.py check_worker_start denies `orca orchestration worker-start` and `start-cursor-worker.sh` when the brief (`--spec-file F`, or inline `--spec TEXT`) fails the same rules; the deny message names the missing parts and points at ~/.agents/skills/triage/AGENT-BRIEF.md. One rule set: the hook calls brief-lint.sh (path next to the dotfiles checkout, fail closed when missing) rather than copying the rules.
- [ ] script/fleet-watch.py: build_issue_start_command writes the issue body as is; when it fails brief-lint, do not start, add label `needs-triage` and comment once per issue head of body `brief-lint: <missing parts>`. build_rework_start_command writes its spec with all five sections filled from what it already knows (PR, head, failure excerpt as Acceptance "the failing check passes", Out of scope "files outside this PR", Verify the failing check, Finish worker_done), so rework always passes.
- [ ] Tests red first: script/tests/brief-lint.test.sh (each missing part, a full brief passes, this brief passes); worker-startup test case refusing a bad brief; hook test in templates/agent-team/.claude/hooks/tests/ for deny and allow; fleet-watch test for the needs-triage path and for rework spec passing lint.

## Out of scope
Rewriting AGENT-BRIEF.md, team-audit.sh, docs prose, any <project-a> file, ship.sh.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
With timeout 300 each: bash script/checks-local.sh, brief-lint.test.sh, the worker-startup test, `python3 -m pytest -q templates/agent-team/.claude/hooks/tests` (or unittest if that is what the folder uses), every script/tests/test_fleet_watch*.py, no-project-names.test.sh, shellcheck -x on the two shell scripts. Paste tails.

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Write ## Self-review against origin/main with the full 40 hex head sha, rewrite it after every push, wait for `gh pr checks <n> --watch --fail-fast` to pass at the final head, then worker_done with worktree path, `git log --oneline origin/main..HEAD`, `git diff --stat origin/main...HEAD`, red then green tails. Then end.
EOF
set +e
out=$(bash "$lint" "$tmp/t8-brief.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "T8 brief should pass (ec=$ec, out=$out)"; fi

# 9. Agent Brief template bold labels count, and a bold label ends the section
cat >"$tmp/bold.md" <<'EOF'
Refs owner/app#21

## Agent Brief
**Acceptance criteria:**
- [ ] it is fixed

**Out of scope:**
- other files

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
set +e
out=$(bash "$lint" "$tmp/bold.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "bold label brief should pass (ec=$ec, out=$out)"; fi
cat >"$tmp/bold-empty.md" <<'EOF'
Refs owner/app#21
**Acceptance criteria:**
**Done condition:**
- not an acceptance item
**Out of scope:**

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
set +e
out=$(bash "$lint" "$tmp/bold-empty.md" 2>&1)
ec=$?
set -e
if [ "$ec" -ne 0 ] && printf '%s' "$out" | grep -q 'missing Acceptance' && printf '%s' "$out" | grep -q 'missing Out of scope'; then ok; else bad "empty bold sections should fail (ec=$ec, out=$out)"; fi

# 11. Verify that does not run checks-local.sh is refused
cat >"$tmp/no-checks-local.md" <<'EOF'
Refs dotfiles#818

## Acceptance
- [ ] Verify runs the workflow's checks.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
timeout 300 bash script/tests/brief-lint.test.sh

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
set +e
out=$(bash "$lint" "$tmp/no-checks-local.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run script/checks-local.sh (in a repo without it: bash ~/dotfiles/script/checks-local.sh)" ]; then ok; else bad "Verify without checks-local.sh (ec=$ec, out=$out)"; fi

# 968. Finish is not the author's to write: a brief with no Finish passes, builder or not.
cat >"$tmp/no-finish.md" <<'EOF'
Refs dotfiles#717
Role: fullstack-dev.

## Acceptance
- [ ] Checks pass.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
set +e
out=$(bash "$lint" "$tmp/no-finish.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "brief with no Finish passes (ec=$ec, out=$out)"; fi

# 969. No Self-review section anywhere in the brief: still passes, and a PR body never needed one.
if ! grep -qi 'self-review' "$tmp/no-finish.md"; then ok; else bad "969 fixture should have no Self-review"; fi

# Type defaults to build. Wording that looks like rework or verify does not change the type.
cat >"$tmp/implied-rework.md" <<'EOF'
Refs owner/app#4
Rework owner/app PR #4 head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

## Acceptance
- [ ] the failing check passes

## Out of scope
files outside this PR

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
bash script/checks-local.sh, then the failing check:
lint broke
EOF
set +e
out=$(bash "$lint" "$tmp/implied-rework.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "rework wording without Type stays build (ec=$ec, out=$out)"; fi

cat >"$tmp/implied-verify.md" <<'EOF'
Refs owner/app#4

Role: qa-sdet. Verify this open PR.

## Acceptance
- [ ] a Verdict for this head is posted

## Out of scope
Merging.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
bash script/checks-local.sh
EOF
set +e
out=$(bash "$lint" "$tmp/implied-verify.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "verify wording without Type stays build (ec=$ec, out=$out)"; fi

lint_exact() {
  local name=$1 file=$2 exp_ec=$3 exp_out=$4
  set +e
  out=$(bash "$lint" "$file" 2>&1)
  ec=$?
  set -e
  if [ "$ec" -eq "$exp_ec" ] && [ "$out" = "$exp_out" ]; then ok; else bad "$name (ec=$ec, out=$out)"; fi
}

cat >"$tmp/type-build.md" <<'EOF'
Refs dotfiles#1026
Type: build
Tests: script/tests/x.test.sh

## Acceptance
- [ ] The script exits 0.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "Type build passes" "$tmp/type-build.md" 0 ""

cat >"$tmp/type-verify.md" <<'EOF'
Refs dotfiles#1026
Type: verify

## Acceptance
- [ ] A Verdict is posted for the head with script/post-verdict.sh.

## Out of scope
Merging.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "Type verify passes" "$tmp/type-verify.md" 0 ""

sed 's#with script/post-verdict.sh#as a comment#' "$tmp/type-verify.md" >"$tmp/type-verify-nofmt.md"
lint_exact "Type verify without the Verdict format is refused" "$tmp/type-verify-nofmt.md" 1 "brief-lint: verify brief must name script/post-verdict.sh or the exact Verdict first line"

sed 's#as a comment#as a comment whose first line is Verdict: PASS head=<40 hex> verifier=<id> author=<id>#' "$tmp/type-verify-nofmt.md" >"$tmp/type-verify-line.md"
lint_exact "Type verify with the exact first line passes" "$tmp/type-verify-line.md" 0 ""

cat >"$tmp/type-unknown.md" <<'EOF'
Refs dotfiles#1026
Type: script

## Acceptance
- [ ] The script exits 0.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "unknown Type is refused" "$tmp/type-unknown.md" 1 "brief-lint: unknown brief type"

cat >"$tmp/type-two.md" <<'EOF'
Refs dotfiles#1026
Type: build
Type: verify

## Acceptance
- [ ] The script exits 0.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "two Type lines are refused" "$tmp/type-two.md" 1 "brief-lint: brief has more than one Type"

cat >"$tmp/rule.md" <<'EOF'
Refs dotfiles#1026
Type: rule/guide change

## Acceptance
- [ ] Builder and verifier both run `rg -n 'old wording'`.

## Out of scope
Do not run `rg -n 'somewhere else'`.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide change with one search command passes" "$tmp/rule.md" 0 ""

cat >"$tmp/rule-short.md" <<'EOF'
Refs dotfiles#1026
Type: rule/guide

## Acceptance
- [ ] Builder runs `rg -n 'old wording'`.
- [ ] Verifier runs `rg -n 'old wording'`.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide repeated command is one command" "$tmp/rule-short.md" 0 ""

cat >"$tmp/rule-git-grep.md" <<'EOF'
Refs dotfiles#1026
Type: rule/guide change

## Acceptance
- [ ] The old wording is gone.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Builder and verifier both run this:
git grep -n 'old wording'
bash script/checks-local.sh
EOF
lint_exact "rule/guide bare git grep line passes" "$tmp/rule-git-grep.md" 0 ""

cat >"$tmp/rule-none.md" <<'EOF'
Refs dotfiles#1026
Type: rule/guide change

## Acceptance
- [ ] Builder and verifier both run the search.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide without a search command" "$tmp/rule-none.md" 1 "brief-lint: rule/guide brief must name one search command for the builder and the verifier"

cat >"$tmp/rule-two.md" <<'EOF'
Refs dotfiles#1026
Type: rule/guide change

## Acceptance
- [ ] Builder and verifier both run `rg -n 'one'` and `rg -n 'two'`.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide with two search commands" "$tmp/rule-two.md" 1 "brief-lint: rule/guide brief must name one search command for the builder and the verifier"

cat >"$tmp/rule-builder.md" <<'EOF'
Refs dotfiles#1026
Type: rule/guide change

## Acceptance
- [ ] Builder runs `rg -n 'old wording'`.

## Out of scope
Unrelated files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide search command without the verifier" "$tmp/rule-builder.md" 1 "brief-lint: rule/guide brief must name one search command for the builder and the verifier"

cat >"$tmp/rework.md" <<'EOF'
Refs dotfiles#1027
Type: rework

## Acceptance
- [ ] Apply the Verdict at https://github.com/mingster/dotfiles/pull/12#issuecomment-99
- [ ] Put a Self-check section in the PR body with the command and its output.

## Out of scope
files outside this PR

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework with Verdict link and Self-check passes" "$tmp/rework.md" 0 ""

cat >"$tmp/rework-nolink.md" <<'EOF'
Refs dotfiles#1027
Type: rework

## Acceptance
- [ ] Read the Verdict and fix the listed items.
- [ ] Put a Self-check section in the PR body with the command and its output.

## Out of scope
files outside this PR

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework without a Verdict link" "$tmp/rework-nolink.md" 1 "brief-lint: rework brief must link the Verdict"

cat >"$tmp/rework-noself.md" <<'EOF'
Refs dotfiles#1027
Type: rework

## Acceptance
- [ ] Apply the Verdict at https://github.com/mingster/dotfiles/pull/12#issuecomment-99

## Out of scope
files outside this PR

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework without a Self-check" "$tmp/rework-noself.md" 1 "brief-lint: rework brief must require a Self-check"

cat >"$tmp/rework-neither.md" <<'EOF'
Refs dotfiles#1027
Type: rework

## Acceptance
- [ ] the failing check passes

## Out of scope
files outside this PR

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework without Verdict link or Self-check" "$tmp/rework-neither.md" 1 $'brief-lint: rework brief must link the Verdict\nbrief-lint: rework brief must require a Self-check'

# qa-sdet with green GitHub Checks does not need checks-local.sh. A builder brief still does.
cat >"$tmp/qa-green.md" <<'EOF'
Refs dotfiles#1031
Role: qa-sdet. Verify the head.

## Acceptance
- [ ] a Verdict is posted

## Out of scope
Merging.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
GitHub Checks are green at this head.
EOF
set +e
out=$(bash "$lint" "$tmp/qa-green.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "qa-sdet green checks (ec=$ec, out=$out)"; fi

cat >"$tmp/builder-green.md" <<'EOF'
Refs dotfiles#1031
Role: fullstack-dev.

## Acceptance
- [ ] the check passes

## Out of scope
Other files.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
GitHub Checks are green at this head.
EOF
set +e
out=$(bash "$lint" "$tmp/builder-green.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run script/checks-local.sh (in a repo without it: bash ~/dotfiles/script/checks-local.sh)" ]; then ok; else bad "builder still needs checks-local.sh (ec=$ec, out=$out)"; fi

template="$here/../../.agents/skills/triage/AGENT-BRIEF.md"
if grep -q 'Type: rule/guide change' "$template" && grep -q 'one search command' "$template" \
  && grep -q 'builder' "$template" && grep -q 'verifier' "$template"; then
  ok
else
  bad "rule/guide template names one search command for the builder and the verifier"
fi

# Scope heading, Leave alone:, and Allowed files / scope boundaries satisfy Out of scope.
cat >"$tmp/scope-heading.md" <<'EOF'
Refs dotfiles#1074

## Scope
Only docs prose under docs/.
Leave alone: changelog.d/ history.

## Acceptance
- [ ] All checks pass.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "Scope heading with Leave alone satisfies Out of scope" "$tmp/scope-heading.md" 0 ""

cat >"$tmp/allowed-files.md" <<'EOF'
Refs owner/app#7889

## Machine-checkable contract
- **Allowed files / scope boundaries:** `web/src/actions/` only; do not touch unrelated pages.

## Acceptance criteria
- [ ] New action passes contract tests.

## Allowed files
- web/src/actions/order.ts

Grill approved: fixture

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "Allowed files / scope boundaries satisfies Out of scope" "$tmp/allowed-files.md" 0 ""

# 1195. checks-local.sh is required only when the target repo has script/checks-local.sh.
mkdir -p "$tmp/repo-without/script" "$tmp/repo-with/script"
: >"$tmp/repo-with/script/checks-local.sh"
set +e
out=$(bash "$lint" "$tmp/no-checks-local.md" "$tmp/repo-without" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "repo without checks-local.sh should pass (ec=$ec, out=$out)"; fi
set +e
out=$(bash "$lint" "$tmp/no-checks-local.md" "$tmp/repo-with" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run script/checks-local.sh (in a repo without it: bash ~/dotfiles/script/checks-local.sh)" ]; then ok; else bad "repo with checks-local.sh still needs it (ec=$ec, out=$out)"; fi

set +e
# 1201. Refs: #n, Closes #n and the other closing words count. --issue-body skips the Refs check.
write_full_brief "$tmp/refs-base.md"
for form in 'Refs: #12' 'Closes #12' 'Fixes mingster/dotfiles#12' 'Resolves #12'; do
  sed "s|^Refs dotfiles#717\$|$form|" "$tmp/refs-base.md" >"$tmp/refs-form.md"
  out=$(bash "$lint" "$tmp/refs-form.md" 2>&1); ec=$?
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "'$form' should count as Refs (ec=$ec, out=$out)"; fi
done
sed '/^Refs dotfiles#717$/d' "$tmp/refs-base.md" >"$tmp/no-refs.md"
out=$(bash "$lint" "$tmp/no-refs.md" 2>&1); ec=$?
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: missing Refs" ]; then ok; else bad "no Refs still fails (ec=$ec, out=$out)"; fi
out=$(bash "$lint" --issue-body "$tmp/no-refs.md" 2>&1); ec=$?
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "--issue-body needs no Refs (ec=$ec, out=$out)"; fi
sed '/^## Out of scope/,/^$/d' "$tmp/no-refs.md" >"$tmp/no-refs-no-scope.md"
out=$(bash "$lint" --issue-body "$tmp/no-refs-no-scope.md" 2>&1); ec=$?
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: missing Out of scope" ]; then ok; else bad "--issue-body still checks the other parts (ec=$ec, out=$out)"; fi

# 1242. A numbered Acceptance list counts like - items.
sed 's|^- \[ \] New script|1. New script|' "$tmp/refs-base.md" >"$tmp/numbered.md"
out=$(bash "$lint" "$tmp/numbered.md" 2>&1); ec=$?
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "numbered Acceptance should pass (ec=$ec, out=$out)"; fi
sed 's|^- \[ \] New script|1) New script|' "$tmp/refs-base.md" >"$tmp/numbered2.md"
out=$(bash "$lint" "$tmp/numbered2.md" 2>&1); ec=$?
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "1) Acceptance should pass (ec=$ec, out=$out)"; fi

# 1324. The dotfiles coordinator brief template passes the lint as written (command placeholders live inside backticks).
tpl_doc="$(cd "$(dirname "$0")/../.." && pwd)/docs/agents/dotfiles-brief-template.md"
sed -n '/^```markdown$/,/^```$/p' "$tpl_doc" | sed '1d;$d' >"$tmp/dotfiles-template.md"
out=$(bash "$lint" "$tmp/dotfiles-template.md" 2>&1); ec=$?
if [ -s "$tmp/dotfiles-template.md" ] && [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "dotfiles brief template should pass brief-lint (ec=$ec, out=$out)"; fi

# 1328. Allowed files naming an owner gated path warns (exit code unchanged); a normal path does not.
allowed_brief() { # <out> <allowed-block>
  { sed -n '1,/^## Verify/p' "$tmp/refs-base.md" | sed '$d'; printf '## Allowed files\n%b\n\n' "$2"; sed -n '/^## Verify/,$p' "$tmp/refs-base.md"; } >"$1"
}
warn_case() { # <label> <want: warn|quiet> <allowed-block> [cwd] [crlf]
  local f="$tmp/allowed-$1.md" o e
  allowed_brief "$f" "$3"
  [ "${5:-}" != crlf ] || sed -i.bak 's/$/\r/' "$f"
  o=$(cd "${4:-$tmp}" && bash "$lint" "$f" 2>&1); e=$?
  if [ "$e" -ne 0 ]; then bad "$1: exit code should stay 0 ($e, $o)"; return; fi
  case "$2:$o" in
    warn:*"warning: Allowed files names owner gated path"*) ok ;;
    quiet:) ok ;;
    *) bad "$1: want $2, got: $o" ;;
  esac
}
warn_case lf warn '- .claude/hooks/guard-bash.py\n\n## Acceptance\n- [ ] A blocked command is refused.'
warn_case crlf warn '- .claude/settings.json' "$tmp" crlf
warn_case comma warn 'src/a.sh, .claude/hooks/x.py, docs/b.md'
warn_case backtick warn '- `.claude/hooks/x.py` and `src/a.sh`'
warn_case template warn '- templates/agent-team/.claude/hooks/guard.py\n\n## Acceptance\n- [ ] A blocked command is refused.'
warn_case normal quiet '- src/brief-lint.sh\n- docs/agents/team-reference.md\n- changelog.d/1-x.md'
mkdir -p "$tmp/globdir" && : >"$tmp/globdir/AGENTS.md"
warn_case glob quiet '- *.md' "$tmp/globdir"
{ sed -n '1,/^## Verify/p' "$tmp/refs-base.md" | sed '$d'; printf 'Allowed files: src/a.sh, .claude/settings.json\n\n'; sed -n '/^## Verify/,$p' "$tmp/refs-base.md"; } >"$tmp/allowed-inline.md"
out=$(bash "$lint" "$tmp/allowed-inline.md" 2>&1); ec=$?
if [ "$ec" -eq 0 ] && [[ "$out" == *".claude/settings.json"* ]]; then ok; else bad "inline Allowed files line should warn ($ec, $out)"; fi

# A bad path, no operand and -h/--help (#1627): the file is never read, so no "missing" lines are printed.
out=$(bash "$lint" "$tmp/no-such-brief.md" 2>&1); ec=$?
if [ "$ec" -eq 2 ] && [[ "$out" == *"brief-lint: cannot read $tmp/no-such-brief.md"* ]] && [[ "$out" != *missing* ]]; then ok; else bad "unreadable file should exit 2 without missing lines ($ec, $out)"; fi
out=$(bash "$lint" --issue-body "$tmp/no-such-brief.md" 2>&1); ec=$?
if [ "$ec" -eq 2 ] && [[ "$out" == *"cannot read"* ]] && [[ "$out" != *missing* ]]; then ok; else bad "--issue-body unreadable file should exit 2 ($ec, $out)"; fi
mkdir -p "$tmp/adir"
out=$(bash "$lint" "$tmp/adir" 2>&1); ec=$?
if [ "$ec" -eq 2 ] && [[ "$out" == *"cannot read"* ]] && [[ "$out" != *missing* ]]; then ok; else bad "a directory should exit 2 ($ec, $out)"; fi
out=$(bash "$lint" 2>&1); ec=$?
if [ "$ec" -eq 2 ] && [[ "$out" == *"Usage: brief-lint.sh"* ]] && [[ "$out" != *missing* ]]; then ok; else bad "no operand should print usage and exit 2 ($ec, $out)"; fi
for flag in -h --help; do
  out=$(bash "$lint" "$flag" 2>&1); ec=$?
  if [ "$ec" -eq 0 ] && [[ "$out" == *"Usage: brief-lint.sh"* ]] && [[ "$out" != *missing* ]]; then ok; else bad "$flag should print usage and exit 0 ($ec, $out)"; fi
done
write_full_brief "$tmp/still-ok.md"
out=$(bash "$lint" "$tmp/still-ok.md" 2>&1); ec=$?
if [ "$ec" -eq 0 ]; then ok; else bad "a readable full brief still passes ($ec, $out)"; fi

# Every missing required part is reported in one run (not just the first), and the exit is 1 once.
cat >"$tmp/no-verify-no-scope.md" <<'EOF'
Refs dotfiles#717

## Acceptance
- [ ] Checks pass.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Finish
Run orca worktree set --worktree active --workspace-status in-review before worker_done.
Self-review, then send worker_done.
EOF
out=$(bash "$lint" "$tmp/no-verify-no-scope.md" 2>&1); ec=$?
if [ "$ec" -eq 1 ] && [ "$out" = "$(printf 'brief-lint: missing Out of scope\nbrief-lint: missing Verify')" ]; then ok; else bad "missing Verify and Out of scope should both print with exit 1 ($ec, $out)"; fi

set +e
# 1840. Installer runs need --dry-run first and a Side effects: line; a script with no --dry-run cannot be run.
extra_brief() { # <out> <extra lines, printf %b>
  { sed -n '1,/^## Out of scope/p' "$tmp/refs-base.md" | sed '$d'; printf '%b\n\n' "$2"; sed -n '/^## Out of scope/,$p' "$tmp/refs-base.md"; } >"$1"
}
lint_case() { # <label> <file> <want ec> <want substring, or empty for no output>
  local o e
  o=$(bash "$lint" "$2" 2>&1); e=$?
  if [ "$e" -ne "$3" ]; then bad "$1: exit $e, want $3 ($o)"; return; fi
  if [ -z "$4" ]; then if [ -z "$o" ]; then ok; else bad "$1: want no output, got: $o"; fi; return; fi
  case "$o" in *"$4"*) ok ;; *) bad "$1: want '$4', got: $o" ;; esac
}
extra_brief "$tmp/inst-nodry.md" '## Steps\n1. Run `bash script/install-fleet-automations.sh --install`.\nSide effects: turns fleet-watch on.'
lint_case "installer run without --dry-run" "$tmp/inst-nodry.md" 1 "brief-lint: the first run of install-fleet-automations.sh must use --dry-run"
extra_brief "$tmp/inst-noside.md" '## Steps\n1. Run `bash script/install-fleet-automations.sh --dry-run --install`, then `bash script/install-fleet-automations.sh --install`.'
lint_case "installer run without Side effects" "$tmp/inst-noside.md" 1 "brief-lint: a brief that runs an installer needs a Side effects: line"
extra_brief "$tmp/inst-ok.md" '## Steps\n1. Run `bash script/install-fleet-automations.sh --dry-run --install` and paste the plan.\n2. Then `bash script/install-fleet-automations.sh --install`.\nSide effects: installs the fleet automations; fleet-watch stays as the owner left it.'
lint_case "installer with --dry-run first and Side effects passes" "$tmp/inst-ok.md" 0 ""
extra_brief "$tmp/inst-late-dry.md" '## Steps\n~/dotfiles/script/install-fleet-automations.sh --install\nbash script/install-fleet-automations.sh --dry-run --install\nSide effects: installs automations.'
lint_case "a --dry-run after the real run does not count" "$tmp/inst-late-dry.md" 1 "must use --dry-run"
extra_brief "$tmp/inst-setup.md" '## Steps\nRun `bash script/setup-orca.sh --dry-run`.\nSide effects: links presets.'
lint_case "setup-*.sh has no --dry-run" "$tmp/inst-setup.md" 1 "brief-lint: setup-orca.sh has no --dry-run, so a brief cannot run it; the owner runs it"
extra_brief "$tmp/inst-root.md" '## Steps\n`DOTFILES_SKIP_SYSTEM_SETUP=1 sh install.sh`\nSide effects: relinks dotfiles.'
lint_case "install.sh has no --dry-run" "$tmp/inst-root.md" 1 "brief-lint: install.sh has no --dry-run"
extra_brief "$tmp/inst-mention.md" '## Problem\nThe `install-fleet-automations.sh` fix is #1838, and `setup-*.sh` or `install.sh` stay as they are.\n\n## Allowed files\n- src/setup-orca.sh\n- install.sh'
lint_case "a bare name or an Allowed files path is not a run" "$tmp/inst-mention.md" 0 ""
{ cat "$tmp/refs-base.md"; printf '\n## Out of scope\nRunning `bash script/install-fleet-automations.sh --install`.\n'; } >"$tmp/inst-oos.md"
lint_case "an installer under Out of scope is not a run" "$tmp/inst-oos.md" 0 ""
extra_brief "$tmp/inst-rm1533.md" 'On each host, in order:\n2. Run script/install-fleet-automations.sh, then confirm with `orca automation list` that wrap-up-daily exists.'
lint_case "rm-1533 step 2 (a prose run, no --dry-run) is refused" "$tmp/inst-rm1533.md" 1 "the first run of install-fleet-automations.sh must use --dry-run"
extra_brief "$tmp/inst-run-name.md" 'Then run `install-fleet-automations.sh --install`.'
lint_case "run before a backtick name counts as a run" "$tmp/inst-run-name.md" 1 "must use --dry-run"
extra_brief "$tmp/inst-problem.md" '## Problem\nThe brief told release-manager to run script/install-fleet-automations.sh with no dry run.'
lint_case "a run described under Problem is context" "$tmp/inst-problem.md" 0 ""

# 1840. A UI brief (Allowed files under web/src/app or a components folder) needs a 390x844 step.
extra_brief "$tmp/ui-none.md" '## Allowed files\n- web/src/app/(store)/page.tsx'
lint_case "UI brief without 390x844" "$tmp/ui-none.md" 1 "brief-lint: UI brief needs a 390x844 phone check step"
extra_brief "$tmp/ui-comp.md" 'Allowed files: `web/src/components/cart/Button.tsx`, docs/x.md'
lint_case "components folder is a UI brief" "$tmp/ui-comp.md" 1 "390x844"
extra_brief "$tmp/ui-ok.md" '## Allowed files\n- web/src/app/(store)/page.tsx\n\nUI-MOCKUP: PASS\nMobile parity: paired #1\n\n## Phone\n- [ ] Screenshot the page at 390x844 with the Orca browser.'
lint_case "UI brief with a 390x844 step passes" "$tmp/ui-ok.md" 0 ""
extra_brief "$tmp/ui-not.md" '## Allowed files\n- src/brief-lint.sh\n- docs/agents/team-reference.md'
lint_case "a non-UI brief needs no 390x844 step" "$tmp/ui-not.md" 0 ""
sed 's|^Refs dotfiles#717$|Refs dotfiles#717\nType: verify\nPost it with script/post-verdict.sh.|' "$tmp/ui-none.md" >"$tmp/ui-verify.md"
lint_case "a verify brief is not held to the UI builder step" "$tmp/ui-verify.md" 0 ""

# 1840. An explicit Type: build brief needs a Tests: line naming test files.
sed '/^Tests: /d' "$tmp/type-build.md" >"$tmp/build-no-tests.md"
lint_case "build brief without Tests:" "$tmp/build-no-tests.md" 1 "brief-lint: build brief needs a Tests: line naming test files"
sed 's|^Tests: .*$|Tests: the usual ones|' "$tmp/type-build.md" >"$tmp/build-vague-tests.md"
lint_case "Tests: with no test file" "$tmp/build-vague-tests.md" 1 "needs a Tests: line"
sed 's|^Tests: .*$|Tests: script/tests/brief-lint.test.sh, script/tests/test_pr_body_gate_builder.py|' "$tmp/type-build.md" >"$tmp/build-tests.md"
lint_case "Tests: naming test files passes" "$tmp/build-tests.md" 0 ""
sed 's|^Tests: .*$|Tests: web/src/lib/cart.spec.ts|' "$tmp/type-build.md" >"$tmp/build-spec.md"
lint_case "a .spec file counts as a test file" "$tmp/build-spec.md" 0 ""

# 1840. The new rules on a sample of fleet-watch's generated brief text: each generated brief still passes.
mkdir -p "$tmp/fw-out" "$tmp/fw-repo/script"
: >"$tmp/fw-repo/script/checks-local.sh"
FLEET_WATCH_LOG_PATH="$tmp/fleet-watch-test.log" python3 - "$here/../fleet-watch.py" "$tmp/fw-repo" "$tmp/fw-out" <<'PY'
import importlib.util, shutil, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location('fleet_watch', sys.argv[1])
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
root, out = sys.argv[2], Path(sys.argv[3])
repo = 'mingster/dotfiles'
pr = {'number': 7, 'headRefOid': 'a' * 40, 'comments': [], 'files': [{'path': 'script/x.sh'}]}
config = {'issue_scan': {'run': 'run_1', 'repo_roots': {repo: root}}}
def spec_of(cmd):
    return cmd[cmd.index('--spec') + 1]
main_red = fw.main_red_issue_body('1', 'https://github.com/x/y/actions/runs/1', 'Tests')
tier0 = fw.tier0_audit_issue_body([dict(pr, mergeCommit={'oid': 'b' * 40}, body='Builder: agent=claude model=sonnet')], repo)
texts = {
    'verifier': fw.build_babysit_spec(repo, pr, 'verifier', ('claude', 'sonnet'), root),
    'fixer': fw.build_babysit_spec(repo, pr, 'fix', ('claude', 'sonnet'), root),
    'rework': spec_of(fw.build_rework_start_command(config, repo, pr)),
    'issue-main-red': spec_of(fw.build_issue_start_command(config, repo, {'number': 9, 'body': main_red})),
    'issue-tier0': spec_of(fw.build_issue_start_command(config, repo, {'number': 10, 'body': tier0})),
}
for name, path in texts.items():
    shutil.copy(path, out / (name + '.md'))
PY
fw_ec=$?
fw_failed=""
for f in "$tmp"/fw-out/*.md; do
  [ -e "$f" ] || continue
  o=$(bash "$lint" "$f" "$tmp/fw-repo" 2>&1) || fw_failed="$fw_failed $(basename "$f" .md): $o;"
done
n_fw=$(find "$tmp/fw-out" -name '*.md' | wc -l | tr -d ' ')
if [ "$fw_ec" -eq 0 ] && [ "$n_fw" -eq 5 ] && [ -z "$fw_failed" ]; then ok; else bad "fleet-watch generated briefs should pass the new rules (python=$fw_ec, n=$n_fw, failed:$fw_failed)"; fi

# 1886. Multibyte text lints the same as its ASCII twin under a UTF-8 locale (BSD awk died with towc).
mb_twin() { # <out> <phrase>
  printf 'Refs #1886\n\n## Acceptance\n- [ ] `%s` and - %s, `x`\n\n## Allowed files\n- src/foo.sh\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "$2" "$2" >"$1"
}
mb_twin "$tmp/mb-ascii.md" 'cash, ATM, paid stand'
mb_twin "$tmp/mb-zh.md" '現金, ATM, 立牌已收款'
mb_a=$(LC_ALL=en_US.UTF-8 bash "$lint" "$tmp/mb-ascii.md" 2>&1); mb_ae=$?
mb_z=$(LC_ALL=en_US.UTF-8 bash "$lint" "$tmp/mb-zh.md" 2>&1); mb_ze=$?
if [ "$mb_ze" -eq "$mb_ae" ] && [ "$mb_z" = "$mb_a" ] && [ "$mb_a" = "brief-lint: missing Out of scope" ]; then ok; else bad "Chinese brief should lint like its ASCII twin (zh ec=$mb_ze out=$mb_z; ascii ec=$mb_ae out=$mb_a)"; fi

# 1901. A multi-backtick line whose last backtick span runs an installer: note_installer clobbered RSTART and
# RLENGTH, so the harvest loop sliced the wrong offset and hung in awk. It must finish fast and lint clean.
mkdir -p "$tmp/inst-repo/script"
printf '#!/usr/bin/env bash\n# supports --dry-run\n' >"$tmp/inst-repo/script/setup-demo.sh"
cat >"$tmp/rstart.md" <<'EOF'
Refs #1901

## Acceptance
- [ ] A test in `bin/run-privacy-journal-export.test.sh` with `PATH` `/usr/bin:/bin` and a fake `runuser` only under a sbin dir fails on main, then run `bash script/setup-demo.sh --dry-run`.

## Out of scope
Nothing else.

## Allowed files
- src/foo.sh

Grill approved: fixture

## Verify
Run bash script/tests/brief-lint.test.sh.

Side effects: none.
EOF
rs_out=$(timeout 5 bash "$lint" "$tmp/rstart.md" "$tmp/inst-repo" 2>&1); rs_ec=$?
if [ "$rs_ec" -eq 0 ] && [ -z "$rs_out" ]; then ok; else bad "multi-backtick installer line should lint in under 5s with no output (ec=$rs_ec, out=$rs_out)"; fi

# 1996. A Verify that runs bun test without --isolate or --parallel warns once on stderr; the exit code stays 0.
bun_brief() { # <out> <verify line> [<section>]
  printf 'Refs #1996\n\n## Acceptance\n- [ ] Done.\n\n## Out of scope\nNothing.\n\n## Allowed files\n- src/foo.sh\n\nGrill approved: fixture\n\n## Verify\n%s\n\n`bash script/checks-local.sh`\n' "$2" >"$1"
}
bun_brief "$tmp/bun-plain.md" '`cd web && bun test src/a src/b`'
bun_out=$(bash "$lint" "$tmp/bun-plain.md" 2>&1 >/dev/null); bun_ec=$?
bun_stdout=$(bash "$lint" "$tmp/bun-plain.md" 2>/dev/null)
if [ "$bun_ec" -eq 0 ] && [ -z "$bun_stdout" ] && [ "$(printf '%s\n' "$bun_out" | grep -c -- '--isolate')" -eq 1 ]; then ok; else bad "plain bun test should warn once on stderr, exit 0 (ec=$bun_ec, stdout=$bun_stdout, stderr=$bun_out)"; fi
bun_two=$(printf '`bun test a`\n`bun test b`'); bun_brief "$tmp/bun-two.md" "$bun_two"
if [ "$(bash "$lint" "$tmp/bun-two.md" 2>&1 | grep -c -- '--isolate')" -eq 1 ]; then ok; else bad "two plain bun test lines should still warn once"; fi
for v in '`bun test --isolate src/a src/b`' '`bun test --parallel=6 src/a`' '`cd web && bun run test`' '`bunx test`'; do
  bun_brief "$tmp/bun-ok.md" "$v"
  bun_o=$(bash "$lint" "$tmp/bun-ok.md" 2>&1); bun_e=$?
  if [ "$bun_e" -eq 0 ] && [ -z "$bun_o" ]; then ok; else bad "no warning expected for $v (ec=$bun_e, out=$bun_o)"; fi
done
printf 'Refs #1996\n\nRun `bun test src/a` by hand.\n\n## Acceptance\n- [ ] `bun test src/a` passes.\n\n## Out of scope\nNothing.\n\n## Allowed files\n- src/foo.sh\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/bun-outside.md"
bun_o=$(bash "$lint" "$tmp/bun-outside.md" 2>&1); bun_e=$?
if [ "$bun_e" -eq 0 ] && [ -z "$bun_o" ]; then ok; else bad "bun test outside Verify should not warn (ec=$bun_e, out=$bun_o)"; fi

# 2246. A Size: S brief naming more than 3 non-test files in Allowed files warns on stderr; the exit code stays 0.
size_brief() { # <out> <allowed files line>
  printf 'Refs #2246\n\nSize: S. Priority: P2.\n\n## Acceptance\n- [ ] Done; bad input is rejected.\n\n## Out of scope\nNothing.\n\n## Allowed files\n%s\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "$2" >"$1"
}
size_brief "$tmp/size-over.md" 'docs/agents/labels.md, templates/agent-team/docs/agents/architect-pm-work.md, script/brief-lint.sh, script/extra.sh, script/tests/brief-lint.test.sh, changelog.d/2246-size-split-rule.md'
size_out=$(bash "$lint" "$tmp/size-over.md" 2>&1 >/dev/null); size_ec=$?
size_stdout=$(bash "$lint" "$tmp/size-over.md" 2>/dev/null)
if [ "$size_ec" -eq 0 ] && [ -z "$size_stdout" ] && [ "$(printf '%s\n' "$size_out" | grep -c '^brief-lint: warning: Size S brief')" -eq 1 ]; then ok; else bad "size:S brief over 3 non-test files should warn once on stderr, exit 0 (ec=$size_ec, stdout=$size_stdout, stderr=$size_out)"; fi
size_brief "$tmp/size-ok.md" 'docs/agents/labels.md, script/brief-lint.sh, script/brief-lint-helper.md, script/tests/brief-lint.test.sh, changelog.d/2246-size-split-rule.md'
size_ok_out=$(bash "$lint" "$tmp/size-ok.md" 2>&1); size_ok_ec=$?
if [ "$size_ok_ec" -eq 0 ] && [ -z "$size_ok_out" ]; then ok; else bad "size:S brief with 3 non-test files plus tests and a changelog fragment should not warn (ec=$size_ok_ec, out=$size_ok_out)"; fi

# 2277. One case per row of the issue's rule table, each through the real brief-lint.sh. Base brief B gets the
# row lines after Out of scope and before ## Verify. Stdout must equal the row's messages exactly.
r_af='brief-lint: missing Allowed files'
r_ga='brief-lint: missing Grill approved'
r_both="$r_af"$'\n'"$r_ga"
r_brief() { # <out> <row lines, printf %b> [no-refs] [verify text]
  local refs='Refs #1\n\n'
  [ "${3:-}" = no-refs ] && refs=''
  printf "${refs}"'## Acceptance\n- [ ] x works\n\n## Out of scope\nother files\n%b\n## Verify\n%s\n' "$2" "${4:-bash script/checks-local.sh}" >"$1"
}
r_check() { # <row> <file> <want ec> <want stdout> [--issue-body]
  local o e
  if [ "${5:-}" = --issue-body ]; then o=$(bash "$lint" --issue-body "$2" 2>/dev/null); e=$?
  else o=$(bash "$lint" "$2" 2>/dev/null); e=$?; fi
  if [ "$e" -eq "$3" ] && [ "$o" = "$4" ]; then ok; else bad "2277 row $1: want ec=$3 out=[$4], got ec=$e out=[$o]"; fi
}
r_row() { # <row> <want ec> <want stdout> <row lines> [verify text]
  r_brief "$tmp/r-$1.md" "$4" '' "${5:-}"
  r_check "$1" "$tmp/r-$1.md" "$2" "$3"
}
fence='```'
g='Grill approved: owner'

# Allowed files forms (build, no Role).
r_row A1 0 '' "## Allowed files\n- src/foo.sh\n\n$g"
r_row A2 0 '' "**Allowed files:** src/foo.sh\n$g"
r_row A3 0 '' "**Allowed files:**\n- src/foo.sh\n\n$g"
r_row A4 1 "$r_af" "$g\n**Allowed files:**"
r_row A5 0 '' "Allowed files: src/foo.sh\n$g"
r_row A6 1 "$r_af" "$g"
r_row A7 1 "$r_af" "**Allowed files:**\nPriority: P2\n- src/foo.sh\n$g"
r_row A8 1 "$r_af" "- **Allowed files / scope boundaries:** src/foo.sh\n$g"
r_row A9 1 "$r_af" "$fence\n## Allowed files\n- src/foo.sh\n$fence\n$g"

# Value grammar (build, no Role, ## Allowed files heading, Grill approved: owner).
r_row V1 0 '' "## Allowed files\n- src/foo.sh\n\n$g"
r_row V2 0 '' "## Allowed files\n- docs/\n\n$g"
r_row V3 1 "$r_af" "## Allowed files\nTBD\n\n$g"
r_row V4 1 "$r_af" "## Allowed files\nTODO.\n\n$g"
r_row V5 1 "$r_af" "## Allowed files\nthe files this PR already changes.\n\n$g"
r_row V6 0 '' "## Allowed files\n- None of web/; only src/x.sh\n\n$g"
r_row V7 1 "$r_af" "## Allowed files\nN/A\n\n$g"
r_row V8 1 "$r_af" "## Allowed files\n\n$g"
r_row V9 1 "$r_af" "## Allowed files\nPriority: P2\n\n$g"
r_row V10 0 '' "## Allowed files\n- \`CHANGELOG.md\`\n\n$g"

# None by kind (## Allowed files with None; no Grill line unless stated).
none='## Allowed files\nNone (issue body only).'
vurl='Verdict: https://github.com/o/r/pull/1#issuecomment-123'
r_row N1 0 '' "Type: verify\n$none" 'bash script/checks-local.sh, then post it with script/post-verdict.sh'
r_row N2 0 '' "Role: architect-pm. x\n$none"
r_row N3 0 '' "Role: release-manager\n$none"
r_row N4 0 '' "Role: qa-sdet. x\n$none"
r_row N5 1 "$r_af" "Type: rework\nRole: architect-pm\n$vurl\n## Acceptance\n- [ ] Self-check in the PR body\n$none"
r_row N6 1 "$r_af" "Type: rule/guide change\nRole: qa-sdet\n## Acceptance\n- [ ] The builder and the verifier both run \`rg -n 'old wording'\`.\n$none"
r_row N7 1 "$r_af" "$none\n\n$g"
r_row N8 0 '' "Type: rework\n$vurl\n## Acceptance\n- [ ] Self-check in the PR body\n## Allowed files\n- src/foo.sh"
r_row N9 1 "$r_af" "Type: verify" 'bash script/checks-local.sh, then post it with script/post-verdict.sh'

# Grill approved (build, no Role, ## Allowed files with - src/foo.sh).
af='## Allowed files\n- src/foo.sh\n'
r_row G1 0 '' "$af\nGrill approved: owner 2026-12-02"
r_row G2 1 "$r_ga" "$af\nGrill approved:"
r_row G3 0 '' "$af\nGrill approved: **coordinator**"
r_row G4 0 '' "$af\n**Grill approved:** coordinator"
r_row G5 1 "$r_ga" "$af\nGrill approved: ****"
r_row G6 1 "$r_both" ""
r_row G7 1 "$r_ga" "$af\n$fence\n$g\n$fence"

# Role reading.
r_row R1 1 "$r_both" "Role: fullstack-dev\n$none"
r_row R2 0 '' "Role: architect-pm, re-scope x\n$none"
r_row R3 1 "$r_both" "Role: fullstack-dev\n$fence\nRole: qa-sdet\n$fence\n$none"

# --issue-body.
r_brief "$tmp/r-I1.md" "" no-refs
r_check I1 "$tmp/r-I1.md" 1 "$r_both" --issue-body
r_brief "$tmp/r-I2.md" "## Allowed files\n- src/foo.sh\n\n$g" no-refs
r_check I2 "$tmp/r-I2.md" 0 '' --issue-body

# Generated briefs: the real generator writes the text, the real brief-lint.sh judges it.
mkdir -p "$tmp/p-out" "$tmp/p-repo/script"
: >"$tmp/p-repo/script/checks-local.sh"
FLEET_WATCH_LOG_PATH="$tmp/fleet-watch-p.log" python3 - "$here/.." "$tmp/p-repo" "$tmp/p-out" "$tmp/r-G6.md" <<'PY'
import importlib.util, shutil, sys
from pathlib import Path
def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod
fw = load('fleet_watch', sys.argv[1] + '/fleet-watch.py')
rg = load('red_gate', sys.argv[1] + '/red-gate.py')
root, out, g6 = sys.argv[2], Path(sys.argv[3]), sys.argv[4]
repo = 'mingster/dotfiles'
pr = {'number': 7, 'headRefOid': 'a' * 40, 'comments': [], 'files': [{'path': 'script/x.sh'}, {'path': 'docs/y.md'}]}
bare = dict(pr, files=[])
config = {'issue_scan': {'run': 'run_1', 'repo_roots': {repo: root}}}
def spec_of(cmd):
    return cmd[cmd.index('--spec') + 1]
tier0 = fw.tier0_audit_issue_body([dict(pr, mergeCommit={'oid': 'b' * 40}, body='Builder: agent=claude model=sonnet')], repo)
paths = {
    'P1': spec_of(fw.build_rework_start_command(config, repo, pr)),
    'P1-nofiles': spec_of(fw.build_rework_start_command(config, repo, bare)),
    'P2': fw.build_babysit_spec(repo, pr, 'verifier', ('claude', 'sonnet'), root),
    'P3': fw.build_babysit_spec(repo, pr, 'fix', ('claude', 'sonnet'), root),
    'P4': spec_of(fw.build_issue_start_command(config, repo, {'number': 10, 'body': tier0})),
}
for name, path in paths.items():
    shutil.copy(path, out / (name + '.md'))
bodies = {
    'P5': rg.issue_body('psql', 'infra: psql\nRole: qa-sdet\nconnection refused'),
    'P6': fw.main_red_issue_body('1', 'https://github.com/x/y/actions/runs/1', 'Tests'),
}
for name, body in bodies.items():
    (out / (name + '-body.md')).write_text(body)
    shutil.copy(spec_of(fw.build_issue_start_command(config, repo, {'number': 11, 'body': body})), out / (name + '.md'))
(out / 'P7.txt').write_text('brief_lint: missing %s' % ' and '.join(fw.brief_lint_missing(g6)))
PY
p_ec=$?
[ "$p_ec" -eq 0 ] && ok || bad "2277 generated briefs: python exited $p_ec"
p_lint() { # <row> <file> <want ec> <want stdout> [--issue-body]
  local o e
  if [ "${5:-}" = --issue-body ]; then o=$(bash "$lint" --issue-body "$2" "$tmp/p-repo" 2>/dev/null); e=$?
  else o=$(bash "$lint" "$2" "$tmp/p-repo" 2>/dev/null); e=$?; fi
  if [ -f "$2" ] && [ "$e" -eq "$3" ] && [ "$o" = "$4" ]; then ok; else bad "2277 row $1: want ec=$3 out=[$4], got ec=$e out=[$o]"; fi
}
p_lint P1 "$tmp/p-out/P1.md" 0 ''
grep -q '^- docs/y.md$' "$tmp/p-out/P1.md" && grep -q '^Grill approved: fleet-watch rework of PR #7, issue Grill carries over$' "$tmp/p-out/P1.md" && ok || bad "2277 row P1: rework brief lists the PR files and the Grill line"
p_lint P1-nofiles "$tmp/p-out/P1-nofiles.md" 1 "$r_af"
p_lint P2 "$tmp/p-out/P2.md" 0 ''
p_lint P3 "$tmp/p-out/P3.md" 0 ''
grep -q '^Grill approved: fleet-watch head-checks fix of PR #7, issue Grill carries over$' "$tmp/p-out/P3.md" && ok || bad "2277 row P3: fixer brief has its Grill line"
p_lint P4 "$tmp/p-out/P4.md" 0 ''
# P5, P6: the raw body misses only Verify, which the issue scan adds; the scanned brief passes.
p_lint P5-body "$tmp/p-out/P5-body.md" 1 'brief-lint: missing Verify' --issue-body
p_lint P5 "$tmp/p-out/P5.md" 0 '' --issue-body
p_lint P6-body "$tmp/p-out/P6-body.md" 1 'brief-lint: missing Verify' --issue-body
p_lint P6 "$tmp/p-out/P6.md" 0 '' --issue-body
if [ "$(cat "$tmp/p-out/P7.txt" 2>/dev/null)" = 'brief_lint: missing Allowed files and Grill approved' ]; then ok; else bad "2277 row P7: got [$(cat "$tmp/p-out/P7.txt" 2>/dev/null)]"; fi
# P8. worker-startup.sh appended builder lines keep row A1 passing; both brief templates pass.
{ cat "$tmp/r-A1.md"; printf '\n## Finish\n'
  ( eval "$(awk '/^builder_(review|sections|stay)_line\(\)/,/^}/' "$here/../worker-startup.sh")"
    builder_review_line; builder_sections_line; builder_stay_line ); } >"$tmp/r-P8a.md"
grep -q 'pr-review.sh' "$tmp/r-P8a.md" && p_lint P8-worker-startup "$tmp/r-P8a.md" 0 '' || bad "2277 row P8: worker-startup lines not appended"
p_lint P8-triage-worker-brief "$here/../../templates/agent-team/docs/agents/triage-worker-brief.md" 0 ''
p_lint P8-dotfiles-brief-template "$tmp/dotfiles-template.md" 0 ''

# 2348. Repo-configured verify command and fleet config repo_roots lookup when target-repo-dir is omitted.
mkdir -p "$tmp/r2348-without/script" "$tmp/r2348-with/script" "$tmp/r2348-conf/.agents"
: >"$tmp/r2348-with/script/checks-local.sh"
printf '# verify-command: bun test --isolate\n' >"$tmp/r2348-conf/.agents/head-checks.conf"
cat >"$tmp/r2348-fleet.json" <<EOF
{
  "repo_roots": {
    "mingster/demo-nochecks": "$tmp/r2348-without",
    "mingster/demo-haschecks": "$tmp/r2348-with",
    "mingster/demo-conf": "$tmp/r2348-conf"
  },
  "verify_commands": {
    "mingster/demo-custom": "npm test"
  }
}
EOF
cat >"$tmp/r2348-nochecks.md" <<'EOF'
Repo: mingster/demo-nochecks
Refs: mingster/demo-nochecks#42

## Acceptance
- [ ] Fix works.

## Out of scope
Nothing else.

## Allowed files
- src/app.ts

Grill approved: owner

## Verify
Run npm test.
EOF
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" "$tmp/r2348-nochecks.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: repo without checks-local.sh resolved via fleet config should pass (ec=$ec, out=$out)"; fi

set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" --issue-body "$tmp/r2348-nochecks.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: --issue-body for repo without checks-local.sh should pass (ec=$ec, out=$out)"; fi

sed 's#mingster/demo-nochecks#mingster/demo-haschecks#g' "$tmp/r2348-nochecks.md" >"$tmp/r2348-haschecks.md"
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" "$tmp/r2348-haschecks.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run script/checks-local.sh (in a repo without it: bash ~/dotfiles/script/checks-local.sh)" ]; then ok; else bad "2348: repo with checks-local.sh resolved via fleet config still requires it (ec=$ec, out=$out)"; fi

sed 's#mingster/demo-nochecks#mingster/demo-custom#g' "$tmp/r2348-nochecks.md" >"$tmp/r2348-custom-ok.md"
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" "$tmp/r2348-custom-ok.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: repo with configured verify_commands passes when command is present (ec=$ec, out=$out)"; fi

sed 's#Run npm test\.#Run pytest.#' "$tmp/r2348-custom-ok.md" >"$tmp/r2348-custom-miss.md"
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" "$tmp/r2348-custom-miss.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run npm test" ]; then ok; else bad "2348: repo with configured verify_commands fails when command is missing (ec=$ec, out=$out)"; fi

sed 's#mingster/demo-nochecks#mingster/demo-conf#g' "$tmp/r2348-nochecks.md" >"$tmp/r2348-conf-miss.md"
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" "$tmp/r2348-conf-miss.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run bun test --isolate" ]; then ok; else bad "2348: repo with head-checks.conf verify-command fails when missing (ec=$ec, out=$out)"; fi

sed 's#Run npm test\.#Run bun test --isolate.#' "$tmp/r2348-conf-miss.md" >"$tmp/r2348-conf-ok.md"
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" "$tmp/r2348-conf-ok.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: repo with head-checks.conf verify-command passes when present (ec=$ec, out=$out)"; fi

# 2348 follow-up: trailing whitespace on # verify-command:, list-form repo_roots in fleet-watch-elon.json,
# ~ expansion in $2, and verify_commands lookup by repo_dir when brief has only Refs: #42.
printf '# verify-command: bun test --isolate   \n' >"$tmp/r2348-conf/.agents/head-checks.conf"
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet.json" bash "$lint" "$tmp/r2348-conf-ok.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: trailing spaces on # verify-command: should be trimmed (ec=$ec, out=$out)"; fi

mkdir -p "$tmp/r2348-none/.agents"
printf '# verify-command: none   \n' >"$tmp/r2348-none/.agents/head-checks.conf"
set +e
out=$(bash "$lint" "$tmp/r2348-nochecks.md" "$tmp/r2348-none" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: trailing spaces on # verify-command: none should pass (ec=$ec, out=$out)"; fi

mkdir -p "$tmp/r2348-home/.claude/state" "$tmp/r2348-home/list-nochecks"
git -C "$tmp/r2348-home/list-nochecks" init -q
git -C "$tmp/r2348-home/list-nochecks" remote add origin https://github.com/owner/list-nochecks.git
printf '{"repo_roots":["%s/r2348-home/list-nochecks"]}\n' "$tmp" >"$tmp/r2348-home/.claude/state/fleet-watch-elon.json"
sed 's#mingster/demo-nochecks#owner/list-nochecks#g' "$tmp/r2348-nochecks.md" >"$tmp/r2348-list.md"
set +e
out=$(HOME="$tmp/r2348-home" env -u FLEET_WATCH_CONFIG -u FLEET_PLACEMENT_CONFIG bash "$lint" "$tmp/r2348-list.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: list-form repo_roots in ~/.claude/state/fleet-watch-elon.json should pass (ec=$ec, out=$out)"; fi

set +e
out=$(HOME="$tmp/r2348-home" env -u FLEET_WATCH_CONFIG -u FLEET_PLACEMENT_CONFIG bash "$lint" "$tmp/r2348-nochecks.md" "~/list-nochecks" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2348: tilde in target-repo-dir should expand (ec=$ec, out=$out)"; fi

mkdir -p "$tmp/r2348-custom-dir"
cat >"$tmp/r2348-fleet-bydir.json" <<EOF
{
  "repo_roots": {"owner/custom-bydir": "$tmp/r2348-custom-dir"},
  "verify_commands": {"owner/custom-bydir": "npm test"}
}
EOF
cat >"$tmp/r2348-shortref-miss.md" <<'EOF'
Refs: #42

## Acceptance
- [ ] Fix works.

## Out of scope
Nothing else.

## Allowed files
- src/app.ts

Grill approved: owner

## Verify
Run pytest.
EOF
set +e
out=$(FLEET_WATCH_CONFIG="$tmp/r2348-fleet-bydir.json" bash "$lint" "$tmp/r2348-shortref-miss.md" "$tmp/r2348-custom-dir" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run npm test" ]; then ok; else bad "2348: verify_commands keyed by slug should apply when repo_dir is passed with short Refs (ec=$ec, out=$out)"; fi

# 2359: a repo without script/checks-local.sh whose configured verify names it accepts the dotfiles copy.
mkdir -p "$tmp/r2359-repo"
printf '{"verify_commands":{"acme/nolocal":"bash script/checks-local.sh"}}\n' >"$tmp/r2359-fleet.json"
r2359() { # <verify line> <repo dir>
  printf 'Refs: acme/nolocal#1\n\n## Acceptance\n- [ ] Fix works.\n\n## Out of scope\nNothing else.\n\n## Allowed files\n- src/app.ts\n\nGrill approved: owner\n\n## Verify\n%s\n' "$1" >"$tmp/r2359.md"
  set +e
  out=$(FLEET_WATCH_CONFIG="$tmp/r2359-fleet.json" bash "$lint" "$tmp/r2359.md" "$2" 2>&1); ec=$?
  set -e
}
for v in 'bash ~/dotfiles/script/checks-local.sh' 'bash $HOME/dotfiles/script/checks-local.sh' 'bash ${HOME}/dotfiles/script/checks-local.sh'; do
  r2359 "$v" "$tmp/r2359-repo"
  if [ "$ec" -eq 0 ]; then ok; else bad "2359: $v accepted without a local script (ec=$ec, out=$out)"; fi
done
r2359 'Run pytest.' "$tmp/r2359-repo"
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run bash script/checks-local.sh (or bash ~/dotfiles/script/checks-local.sh)" ]; then ok; else bad "2359: rejection names the dotfiles pattern (ec=$ec, out=$out)"; fi
mkdir -p "$tmp/r2359-repo/script" && : >"$tmp/r2359-repo/script/checks-local.sh"
r2359 'bash ~/dotfiles/script/checks-local.sh' "$tmp/r2359-repo"
if [ "$ec" -eq 1 ]; then ok; else bad "2359: a repo with its own script still needs the configured command (ec=$ec, out=$out)"; fi

# 2369: Allowed files naming 2 or more decision scripts without a Decision owner: line warns on stderr; exit stays 0.
d2369() { # <allowed files line> <extra line after the section> [size line]
  printf 'Refs #2369\n\n%s\n\n## Acceptance\n- [ ] Done; bad input is rejected.\n\n## Out of scope\nNothing.\n\n## Allowed files\n%s\n%b\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "${3:-}" "$1" "$2" >"$tmp/d2369.md"
  d_err=$(bash "$lint" "$tmp/d2369.md" 2>&1 >/dev/null); d_ec=$?
  d_out=$(bash "$lint" "$tmp/d2369.md" 2>/dev/null)
}
d_msg='brief-lint: warning: Allowed files names 2 or more decision scripts and the brief has no Decision owner: line'
for a in '- script/usage-gate.py\n- script/worker-placement.py' '`script/fleet-watch.py`, `script/pr-review.sh`.' 'script/worker-startup.sh usage-gate.py'; do
  d2369 "$(printf '%b' "$a")" ''
  if [ "$d_ec" -eq 0 ] && [ -z "$d_out" ] && [[ "$d_err" == "$d_msg"* ]] && [ "$(printf '%s\n' "$d_err" | wc -l | tr -d ' ')" -eq 1 ]; then ok; else bad "2369: $a should warn once (ec=$d_ec, stdout=$d_out, stderr=$d_err)"; fi
done
d2369 'script/usage-gate.py, script/worker-placement.py' 'Decision owner:\n'
if [ "$d_ec" -eq 0 ] && [[ "$d_err" == "$d_msg"* ]]; then ok; else bad "2369: an empty Decision owner: line still warns (ec=$d_ec, stderr=$d_err)"; fi
for o in 'Decision owner: usage-gate.py' '- **Decision owner:** `usage-gate.py`'; do
  d2369 'script/usage-gate.py, script/worker-placement.py' "$o\n"
  if [ "$d_ec" -eq 0 ] && [ -z "$d_out$d_err" ]; then ok; else bad "2369: $o should be quiet (ec=$d_ec, stdout=$d_out, stderr=$d_err)"; fi
done
d2369 'script/usage-gate.py, ./script/usage-gate.py, script/tests/worker-startup.test.sh, script/brief-lint.sh' ''
if [ "$d_ec" -eq 0 ] && [ -z "$d_out$d_err" ]; then ok; else bad "2369: one decision script should be quiet (ec=$d_ec, stdout=$d_out, stderr=$d_err)"; fi
d2369 'script/usage-gate.py, script/worker-placement.py, script/extra.sh' 'Decision owner: usage-gate.py\n' 'Size: S'
if [ "$d_ec" -eq 0 ] && [ -z "$d_out$d_err" ]; then ok; else bad "2369: the owner line is not an extra Size S file (ec=$d_ec, stderr=$d_err)"; fi

# 2501: a qa-sdet or fullstack-dev brief naming iOS simulator work needs a Simulator: line (placement routes on it).
s2501() { # <role> <acceptance item> <allowed files> [extra header lines] [verify body]
  printf 'Refs #2501\nRole: %s\n%b\n## Acceptance\n- [ ] %s\n\n## Out of scope\nNothing.\n\n## Allowed files\n- %s\n\nGrill approved: fixture\n\n## Verify\n%b\n' \
    "$1" "${4:-}" "$2" "$3" "${5:-bash script/checks-local.sh}" >"$tmp/s2501.md"
  set +e
  out=$(bash "$lint" "$tmp/s2501.md" 2>&1); ec=$?
  set -e
}
s_msg='brief-lint: iOS simulator work needs a Simulator: line; add Simulator: yes or Simulator: no'
for role in qa-sdet fullstack-dev fullstack-dev-strong; do
  for item in 'Run xcodebuild test on the app scheme.' 'Run `bash scripts/build-and-test.sh` and report.' 'iOS unit tests pass.' 'Attach a simulator screenshot of the login page.'; do
    s2501 "$role" "$item" src/app.ts
    if [ "$ec" -eq 1 ] && [ "$out" = "$s_msg" ]; then ok; else bad "2501: $role brief with '$item' and no Simulator: line fails (ec=$ec, out=$out)"; fi
  done
done
for a in 'ios/App/LoginView.swift' 'apps/iOS/Model.swift'; do
  s2501 fullstack-dev 'Login works.' "$a" 'UI-MOCKUP: PASS\nMobile parity: paired #1\n'
  if [ "$ec" -eq 1 ] && [ "$out" = "$s_msg" ]; then ok; else bad "2501: Allowed files $a without Simulator: fails (ec=$ec, out=$out)"; fi
done
s2501 qa-sdet 'Report the Verdict.' src/app.ts '' '```bash\nxcodebuild test -scheme App -only-testing:AppTests/One\nbash script/checks-local.sh\n```'
if [ "$ec" -eq 1 ] && [ "$out" = "$s_msg" ]; then ok; else bad "2501: xcodebuild inside a Verify fence counts (ec=$ec, out=$out)"; fi
for sim in 'Simulator: yes' 'Simulator: no' 'simulator: YES'; do
  s2501 qa-sdet 'iOS unit tests pass.' ios/App/LoginView.swift "$sim\n"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2501: '$sim' passes (ec=$ec, out=$out)"; fi
done
for sim in 'Simulator: maybe' 'Simulator:' '- Simulator: yes' '**Simulator:** yes'; do
  s2501 fullstack-dev 'iOS unit tests pass.' src/app.ts "$sim\n"
  if [ "$ec" -eq 1 ] && [ "$out" = "$s_msg" ]; then ok; else bad "2501: '$sim' is not a line placement reads (ec=$ec, out=$out)"; fi
done
# Not iOS work: other roles, Out of scope and Context mentions, look-alike paths, and the simulator shutdown Finish line.
s2501 architect-pm 'iOS unit tests pass.' src/app.ts
if [ "$ec" -eq 0 ]; then ok; else bad "2501: architect-pm is not checked (ec=$ec, out=$out)"; fi
for a in 'scenarios/login.feature' 'src/portfolios/list.ts' 'docs/ios.md'; do
  s2501 fullstack-dev 'Works.' "$a"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2501: Allowed files $a is not iOS (ec=$ec, out=$out)"; fi
done
printf 'Refs #2501\nRole: qa-sdet\n\n## Context\nThe last verifier ran xcodebuild and iOS unit tests on the wrong host.\n\n## Acceptance\n- [ ] Done.\n- [ ] Before worker_done, shut down any simulator, emulator or dev server you started.\n\n## Out of scope\nxcodebuild, build-and-test.sh and simulator screenshot work.\n\n## Allowed files\n- src/app.ts\n\n## Verify\nbash script/checks-local.sh\n' >"$tmp/s2501-quiet.md"
set +e
out=$(bash "$lint" "$tmp/s2501-quiet.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2501: Context, Out of scope and the shutdown line are not iOS work (ec=$ec, out=$out)"; fi

# 2518: a Verify command that runs xcodebuild test or test-without-building needs -only-testing:.
x2518() { # <Verify command lines>
  printf 'Refs #2518\n\n## Acceptance\n- [ ] Done.\n\n## Out of scope\nNothing.\n\n## Allowed files\n- src/app.ts\n\nGrill approved: fixture\n\n## Verify\n```bash\n%s\nbash script/checks-local.sh\n```\n' "$1" >"$tmp/x2518.md"
  set +e
  out=$(bash "$lint" "$tmp/x2518.md" 2>&1); ec=$?
  set -e
}
x_msg='brief-lint: Verify runs xcodebuild test without -only-testing:; scope it with -only-testing:<Target>/<Suite>'
while IFS= read -r cmd; do
  x2518 "$cmd"
  if [ "$ec" -eq 1 ] && [ "$out" = "$x_msg" ]; then ok; else bad "2518: '$cmd' should fail (ec=$ec, out=$out)"; fi
done <<'EOF'
xcodebuild -project App.xcodeproj -scheme App test
xcodebuild -parallel-testing-enabled NO test
xcodebuild -scheme App 'test'
xcodebuild -scheme App "test-without-building"
xcodebuild test -only-testing:AppTests/One & xcodebuild test
xcodebuild test -only-testing:AppTests/One && xcodebuild test
xcodebuild test -only-testing:AppTests/One; xcodebuild test
xcodebuild test -only-testing:AppTests/One || xcodebuild test
xcodebuild test-without-building -scheme App
xcodebuild -scheme test test
xcodebuild test | xcpretty
(cd ios && xcodebuild test)
xcodebuild test>build.log 2>&1
xcodebuild test # -only-testing:AppTests/One
DEVELOPER_DIR=/Applications/Xcode.app env time command /usr/bin/xcodebuild test
xcrun xcodebuild -scheme App test
timeout 600 xcodebuild -scheme App test
- Run xcodebuild -scheme App test and paste the tail.
EOF
x2518 $'xcodebuild test -only-testing:AppTests/One\nxcodebuild -scheme App test'
if [ "$ec" -eq 1 ] && [ "$out" = "$x_msg" ]; then ok; else bad "2518: a scoped line does not cover an unscoped next line (ec=$ec, out=$out)"; fi
x2518 'Run `xcodebuild -scheme App test` and paste the tail.'
if [ "$ec" -eq 1 ] && [ "$out" = "$x_msg" ]; then ok; else bad "2518: inline backticks are stripped (ec=$ec, out=$out)"; fi
x2518 'Run `xcodebuild test` with `-only-testing:AppTests/One` if needed.'
if [ "$ec" -eq 1 ] && [ "$out" = "$x_msg" ]; then ok; else bad "2518: each backtick span is its own command (ec=$ec, out=$out)"; fi
x2518 'Use -only-testing:AppTests/One, then xcodebuild -scheme App test'
if [ "$ec" -eq 1 ] && [ "$out" = "$x_msg" ]; then ok; else bad "2518: -only-testing: before xcodebuild does not scope it (ec=$ec, out=$out)"; fi
x2518 'Run `xcodebuild test -only-testing:AppTests/One` and paste the tail.'
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2518: a scoped backtick span passes (ec=$ec, out=$out)"; fi
while IFS= read -r cmd; do
  x2518 "$cmd"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2518: '$cmd' should pass (ec=$ec, out=$out)"; fi
done <<'EOF'
xcodebuild test -scheme App -only-testing:AppTests/MyTests
xcodebuild -scheme test build
xcodebuild -project App.xcodeproj build
xcodebuild -scheme App 'test' -only-testing:AppTests
xcodebuild -scheme App -destination 'platform=iOS Simulator,name=test' build
Don't run the full suite; it hangs the simulator.
EOF
x2518 $'xcodebuild test -scheme App \\\n  -only-testing:AppTests/MyTests'
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2518: a backslash continuation joins the next line (ec=$ec, out=$out)"; fi
printf 'Refs #2518\n\n## Acceptance\n- [ ] Done.\n\n## Out of scope\nxcodebuild test on the whole suite.\n\n## Allowed files\n- src/app.ts\n\nGrill approved: fixture\n\n## Verify\nbash script/checks-local.sh\n' >"$tmp/x2518-out.md"
set +e
out=$(bash "$lint" "$tmp/x2518-out.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2518: xcodebuild test outside Verify is not checked (ec=$ec, out=$out)"; fi

# 2434. Guardrails on a build brief: catch-all roots, a failure-path criterion for guarded paths, size:L, more than 8 files.
set +e
g2434() { # <allowed lines> [acceptance item] [extra lines] [type/role head]
  printf '%bRefs #2434\nCause: user-bug\nEvidence: repro in script/tests/brief-lint.test.sh\n\n## Acceptance\n- [ ] %s\n\n## Out of scope\nNothing.\n\n## Allowed files\n%b\n\n%b\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' \
    "${4:-}" "${2:-it works.}" "$1" "${3:-}" >"$tmp/g2434.md"
}
g_run() { out=$(bash "$lint" "$@" "$tmp/g2434.md" 2>"$tmp/g2434.err"); ec=$?; err=$(cat "$tmp/g2434.err"); }
neg_msg='brief-lint: missing negative-path Acceptance item'
broad_msg='brief-lint: missing narrow Allowed files'
for root in changelog.d/ changelog.d 'changelog.d/*' web/src/actions/ web/src/lib/ web/src/lib web/src/lib/** script/ ./script/ 'script/**/*' '`script/`,'; do
  g2434 "- $root" 'A bad input is rejected.'
  g_run
  if [ "$ec" -eq 1 ] && [[ "$out" == "$broad_msg"* ]]; then ok; else bad "2434: broad root $root should fail (ec=$ec, out=$out)"; fi
done
for narrow in changelog.d/2434-x.md web/src/lib/money/ web/src/actions/store/ web/src/lib/pay/money.ts script/brief-lint.sh script/lib/ 'docs/ (one new script)'; do
  g2434 "- $narrow" 'A bad input is rejected.'
  g_run
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2434: $narrow should pass (ec=$ec, out=$out)"; fi
done
for guarded in script/a.sh bin/tool web/src/lib/auth/session.ts web/src/oauth-callback.ts src/security.ts hooks/check-thing.py; do
  g2434 "- $guarded"
  g_run
  if [ "$ec" -eq 1 ] && [[ "$out" == "$neg_msg"* ]]; then ok; else bad "2434: $guarded with no failure path should fail (ec=$ec, out=$out)"; fi
done
for item in 'A bad input is rejected.' 'The command exits 2 on no file.' 'A malformed brief reports an error.' 'The start is refused.' 'Negative case covered.'; do
  g2434 '- script/a.sh' "$item"
  g_run
  if [ "$ec" -eq 0 ]; then ok; else bad "2434: '$item' is a failure path (ec=$ec, out=$out)"; fi
done
# Change 2 of #2490, exact lists: every Must match path with no failure path fails; every Must not match path passes.
# Both modes: the issue body (fleet-watch) and the start brief (worker-startup).
for mode in --issue-body ''; do
  for guarded in script/x.sh bin/run tools/check-docs.sh web/src/parsers/token.ts src/lib/parser.ts .claude/hooks/guard-bash.py web/src/auth/session.ts lib/oauth_client.py Web/Src/Auth/Session.ts; do
    g2434 "- $guarded"
    g_run $mode
    if [ "$ec" -eq 1 ] && [[ "$out" == "$neg_msg"* ]]; then ok; else bad "2490: guarded $guarded ($mode) with no failure path should fail (ec=$ec, out=$out)"; fi
  done
  for plain in src/foo.sh web/src/app/page.tsx docs/guardrails.md src/authors.ts scripts.md 'docs/a.md (the script)'; do
    g2434 "- $plain" 'it works.' '## Phone\n- [ ] Screenshot the page at 390x844.\n\nUI-MOCKUP: PASS\nMobile parity: paired #1\n'
    g_run $mode
    if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2490: $plain ($mode) is not guarded (ec=$ec, out=$out)"; fi
  done
  # Review FAIL 2 of PR #2487: a parser path with only "it works" under Acceptance fails.
  g2434 '- web/src/parsers/token.ts' 'it works'
  g_run $mode
  if [ "$ec" -eq 1 ] && [[ "$out" == "$neg_msg"* ]]; then ok; else bad "2490: web/src/parsers/token.ts ($mode) with only 'it works' should fail (ec=$ec, out=$out)"; fi
done
for plain in src/authors.ts docs/a.md; do
  g2434 "- $plain"
  g_run
  if [ "$ec" -eq 0 ]; then ok; else bad "2434: $plain needs no failure path (ec=$ec, out=$out)"; fi
done
# Exempt: verify, rework, exempt roles and canned script briefs.
g2434 '- script/' 'it works.' '' 'Role: qa-sdet\n'
g_run
if [ "$ec" -eq 0 ]; then ok; else bad "2434: an exempt role is not checked (ec=$ec, out=$out)"; fi
for canned in 'fleet-watch rework of PR #7' 'fleet-watch head-checks fix of PR #7' 'main-red auto-file rule (coordinator)' 'red-gate auto-file rule (coordinator)'; do
  g2434 '- script/'
  sed -i.bak "s/^Grill approved: fixture/Grill approved: $canned/" "$tmp/g2434.md"
  g_run
  if [ "$ec" -eq 0 ]; then ok; else bad "2434: canned brief '$canned' is not checked (ec=$ec, out=$out)"; fi
done
# Missing sections still report themselves.
printf 'Refs #2434\nGrill approved: x\n' >"$tmp/g2434.md"
g_run
if [ "$ec" -eq 1 ] && [[ "$out" == *'missing Acceptance'* && "$out" == *'missing Allowed files'* ]]; then ok; else bad "2434: missing sections (ec=$ec, out=$out)"; fi
# More than 8 non-test files warns and keeps the exit code; 8 is quiet.
nine=$(printf -- '- docs/f%s.md\\n' 1 2 3 4 5 6 7 8 9)
g2434 "$nine"
g_run
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [[ "$err" == *'9 non-test files'* ]]; then ok; else bad "2434: 9 files warns (ec=$ec, out=$out, err=$err)"; fi
g2434 "${nine%- docs/f9.md\\n}- script/tests/a.test.sh" 'A bad input is rejected.'
g_run
if [ "$ec" -eq 0 ] && [ -z "$err" ]; then ok; else bad "2434: 8 files plus a test is quiet (ec=$ec, err=$err)"; fi
# size:L with ready-for-agent, by label or by Size line; either alone is fine.
size_msg='brief-lint: missing size:L slicing'
g2434 '- docs/a.md'
g_run --issue-body --labels 'ready-for-agent,size:L'
if [ "$ec" -eq 1 ] && [[ "$out" == "$size_msg"* ]]; then ok; else bad "2434: size:L + ready-for-agent fails (ec=$ec, out=$out)"; fi
for l in 'needs-triage,size:L' 'tracking,size:L' 'ready-for-agent,size:S' 'ready-for-agent,size:Large' ''; do
  g_run --issue-body --labels "$l"
  if [ "$ec" -eq 0 ]; then ok; else bad "2434: labels '$l' pass (ec=$ec, out=$out)"; fi
done
g2434 '- docs/a.md' 'it works.' 'Size: L\n'
g_run --issue-body --labels ready-for-agent
if [ "$ec" -eq 1 ] && [[ "$out" == "$size_msg"* ]]; then ok; else bad "2434: Size: L line + ready-for-agent fails (ec=$ec, out=$out)"; fi
bash "$lint" --issue-body --labels >/dev/null 2>&1
if [ $? -eq 2 ]; then ok; else bad "2434: --labels with no value is a usage error"; fi

# 2714, 3182 (R15), 3291. App UI files require UI-MOCKUP: PASS or UX reviewed: (Sales reviewed: cannot bypass); wording/locale files require bot:sales-agent or explicit exempt.
app_ui_msg='brief-lint: App UI brief requires UI-MOCKUP: PASS or UX reviewed: exempt (<reason>) (Sales reviewed: does not satisfy UI review)'
sales_msg='brief-lint: wording/locale brief must be reviewed by bot:sales-agent by default (add Sales reviewed: Yes (bot:sales-agent <date>) or Sales reviewed: exempt (<reason>))'
phone2714='## Phone\n- [ ] Screenshot the page at 390x844.\n'
s2714() { # <allowed path> <sales line> [type/role head]
  g2434 "- $1" 'it works.' "$phone2714\nSimulator: no\nMobile parity: paired #1\n$2\n" "${3:-}"
}
for f in web/src/app/page.tsx 'web/src/app/(store)/page.tsx' 'src/Widget.tsx (one label)' web/src/components/cart/ ios/App/LoginView.swift ios/App/Views/Login.swift \
  app/src/main/ui/LoginScreen.kt app/src/main/components/Card.kt; do
  s2714 "$f" ''
  g_run
  if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "2714: $f without UX review fails (ec=$ec, out=$out)"; fi
  g_run --issue-body --labels 'ready-for-agent,role:dev'
  if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "2714: $f issue body without UX review fails (ec=$ec, out=$out)"; fi
done
for f in web/src/app/i18n/locales/en/translation.json locales/tw/translation.json \
  web/locales/tw.json translation.json ios/App/Localizable.xcstrings app/src/main/res/values/strings.xml \
  app/src/main/res/values-ja/strings_store.xml web/content/marketing.json; do
  s2714 "$f" ''
  g_run
  if [ "$ec" -eq 1 ] && [ "$out" = "$sales_msg" ]; then ok; else bad "2714: $f without a Sales line fails (ec=$ec, out=$out)"; fi
  g_run --issue-body --labels 'ready-for-agent,role:dev'
  if [ "$ec" -eq 1 ] && [ "$out" = "$sales_msg" ]; then ok; else bad "2714: $f issue body without a Sales line fails (ec=$ec, out=$out)"; fi
done
for line in 'Sales reviewed: Yes (bot:sales-agent 2026-12-30)' 'Sales reviewed: Yes (sales-marketing 2026-12-20)' \
  'Sales reviewed: Yes (bot:sales-agent 2027-01-02, wording approved)' \
  'Sales reviewed: Yes (bot:sales-agent 2027-01-02, no changes needed)' \
  'Sales reviewed: Yes (bot:sales-agent 2027-01-02, approved without changes)' \
  '- **Sales reviewed:** Yes (bot:sales-agent)' 'Sales reviewed: exempt (single-locale owner verbatim only)' \
  'Sales reviewed: exempt (pure logic fix, zero UI or wording change)' 'Sales reviewed: exempt (僅限繁中原文)'; do
  s2714 web/locales/en/translation.json "$line"
  g_run
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2714/3291: '$line' passes for wording file (ec=$ec, out=$out)"; fi
  s2714 web/src/app/page.tsx "$line"
  g_run
  if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "3182: '$line' cannot bypass UX review for App UI (ec=$ec, out=$out)"; fi
done
# 3291, 3639: wording/locale briefs reject self-stamped Sales reviewed: lines, placeholders, and pending or negated Yes (...) lines.
for line in 'Sales reviewed: owner 2026-12-30' 'Sales reviewed: Yes (coordinator hand-translated)' \
  'Sales reviewed: Yes (owner 2026-12-30)' 'Sales reviewed: Yes' 'Sales reviewed: bot:sales-agent' \
  'Sales reviewed: Yes (bot:sales-agent pending)' 'Sales reviewed: Yes (not sent to bot:sales-agent)' \
  'Sales reviewed: Yes (sales-marketing pending)' 'Sales reviewed: Yes (not sent to sales-marketing)' \
  'Sales reviewed: Yes (bot:sales-agent TBD)' 'Sales reviewed: Yes (bot:sales-agent todo)' \
  'Sales reviewed: Yes (bot:sales-agent to-do)' 'Sales reviewed: Yes (waiting on bot:sales-agent)' \
  'Sales reviewed: Yes (awaiting bot:sales-agent)' 'Sales reviewed: Yes (bot:sales-agent not yet)' \
  'Sales reviewed: Yes (never sent to bot:sales-agent)' 'Sales reviewed: Yes (skipped bot:sales-agent)' \
  'Sales reviewed: Yes (unreviewed by bot:sales-agent)' 'Sales reviewed: Yes (needs bot:sales-agent)' \
  'Sales reviewed: Yes (bot:sales-agent needed)' 'Sales reviewed: Yes (no review from bot:sales-agent)' \
  'Sales reviewed: Yes (without bot:sales-agent)' 'Sales reviewed: Yes (bot:sales-agent) pending' \
  'Sales reviewed: Yes (bot:sales-agent n/a)' \
  'Sales reviewed: exempt' 'Sales reviewed: exempt ()' 'Sales reviewed: exempt (TBD)' 'Sales reviewed: exempt (pending)' \
  'Sales reviewed: No' 'Sales reviewed: TBD' '```\nSales reviewed: Yes (bot:sales-agent 2026-12-30)\n```'; do
  s2714 web/locales/en/translation.json "$line"
  g_run
  if [ "$ec" -eq 1 ] && [ "$out" = "$sales_msg" ]; then ok; else bad "3291: '$line' must fail on wording brief (ec=$ec, out=$out)"; fi
  g_run --issue-body --labels 'ready-for-agent,role:dev'
  if [ "$ec" -eq 1 ] && [ "$out" = "$sales_msg" ]; then ok; else bad "3291: '$line' must fail on wording issue body (ec=$ec, out=$out)"; fi
done
# 3291: combined App UI + locale brief requires both UX review and bot:sales-agent review (cannot bypass via UI-MOCKUP: PASS or owner stamp).
g2434 '- web/src/app/page.tsx\n- web/locales/en/translation.json' 'it works.' \
  "$phone2714\nSimulator: no\nMobile parity: paired #1\nUI-MOCKUP: PASS\nSales reviewed: owner 2026-12-30\n"
g_run
if [ "$ec" -eq 1 ] && [ "$out" = "$sales_msg" ]; then ok; else bad "3291: UI+locale brief with owner Sales stamp fails (ec=$ec, out=$out)"; fi
g2434 '- web/src/app/page.tsx\n- web/locales/en/translation.json' 'it works.' \
  "$phone2714\nSimulator: no\nMobile parity: paired #1\nUI-MOCKUP: PASS\nSales reviewed: Yes (bot:sales-agent 2026-12-30)\n"
g_run
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "3291: UI+locale brief with UI-MOCKUP: PASS and bot:sales-agent passes (ec=$ec, out=$out)"; fi
for line in 'UI-MOCKUP: PASS' '- `UI-MOCKUP: PASS` (issue comment)'; do
  s2714 web/src/app/page.tsx "$line"
  g_run
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2714: '$line' passes for web/src/app/page.tsx (ec=$ec, out=$out)"; fi
  s2714 web/locales/en/translation.json "$line"
  g_run
  if [ "$ec" -eq 1 ] && [ "$out" = "$sales_msg" ]; then ok; else bad "3291: '$line' alone does not bypass bot:sales-agent for wording file (ec=$ec, out=$out)"; fi
done
# A line that is empty, says no, or has no reason is not a review, and neither is a fence, a to-do or PASS+TWEAKS.
for line in 'Sales reviewed:' 'Sales reviewed: TBD' 'Sales reviewed: pending' 'Sales reviewed: No' 'Sales reviewed: exempt' 'Sales reviewed: exempt ()' 'UI-MOCKUP: PASS+TWEAKS' \
  'UI-MOCKUP: REVISE' '- [ ] UI-MOCKUP: PASS' 'Wait for UI-MOCKUP: PASS first.' '```\nSales reviewed: Yes (x)\n```'; do
  s2714 web/src/app/page.tsx "$line"
  g_run
  if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "2714: '$line' is not a UI review (ec=$ec, out=$out)"; fi
done
for f in web/src/actions/store/update.ts web/src/app/api/orders/route.ts web/src/app/api/orders/ src/Button.test.tsx ios/App/ReviewService.swift app/src/main/Repo.kt package.json docs/a.md; do
  s2714 "$f" ''
  g_run
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2714: $f needs no Sales line (ec=$ec, out=$out)"; fi
done
# An issue body is held to it only when ready-for-agent with role:dev or role:growth.
s2714 web/src/app/page.tsx ''
g_run --issue-body --labels 'role:growth,ready-for-agent'
if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "2714: role:growth issue body fails (ec=$ec, out=$out)"; fi
g_run --issue-body --labels 'role:ux,ready-for-agent'
if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "2794: role:ux issue body fails without UX review (ec=$ec, out=$out)"; fi
for line in 'UX reviewed: Yes (ux-uat 2026-12-21)' '- **UX reviewed:** Yes (ux-uat)' 'UX reviewed: exempt (pure logic fix, zero UI or wording change)' \
  'UI-MOCKUP: PASS'; do
  s2714 web/src/app/page.tsx "$line"
  g_run
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2794: '$line' passes for web/src/app/page.tsx (ec=$ec, out=$out)"; fi
  g_run --issue-body --labels 'role:ux,ready-for-agent'
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2794: '$line' passes for role:ux web/src/app/page.tsx (ec=$ec, out=$out)"; fi
done
for line in 'UX reviewed:' 'UX reviewed: TBD' 'UX reviewed: pending' 'UX reviewed: No' 'UX reviewed: exempt' 'UX reviewed: exempt ()' \
  'UX reviewed: not yet' '```\nUX reviewed: Yes (ux-uat)\n```'; do
  s2714 web/src/app/page.tsx "$line"
  g_run
  if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "2794: '$line' is rejected (ec=$ec, out=$out)"; fi
  g_run --issue-body --labels 'role:ux,ready-for-agent'
  if [ "$ec" -eq 1 ] && [ "$out" = "$app_ui_msg" ]; then ok; else bad "2794: '$line' is rejected for role:ux (ec=$ec, out=$out)"; fi
done
for l in 'needs-triage,role:dev' 'needs-triage,role:ux' 'ready-for-agent,role:ops' 'ready-for-agent,role:muggle' ready-for-agent ''; do
  g_run --issue-body --labels "$l"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2714: labels '$l' are not checked (ec=$ec, out=$out)"; fi
done
s2714 web/src/app/page.tsx '' 'Role: qa-sdet\n'
g_run
if [ "$ec" -eq 0 ]; then ok; else bad "2714: an exempt role is not checked (ec=$ec, out=$out)"; fi
s2714 web/src/app/page.tsx ''
sed -i.bak 's/^Grill approved: fixture/Grill approved: fleet-watch rework of PR #7/' "$tmp/g2434.md"
g_run
if [ "$ec" -eq 0 ]; then ok; else bad "2714: a canned rework is not checked (ec=$ec, out=$out)"; fi

# 2716, 3182 (R15). All UI briefs and Store Admin issue bodies need a Mobile parity line.
parity_msg='brief-lint: Store Admin issue needs a Mobile parity: line (paired #<n>, deferred #<n> or web-only (<reason>))'
ui_parity_msg='brief-lint: UI brief needs a Mobile parity: line (paired #<n>, deferred #<n>, or web-only (<reason>))'
m2716() { # <allowed lines> <parity line> [type/role head]
  g2434 "$1" 'it works.' "$phone2714\n$2\n" "${3:-}"
  g_run --issue-body
}
m_fails() { if [ "$ec" -eq 1 ] && { [ "$out" = "$parity_msg" ] || [ "$out" = "$ui_parity_msg" ]; }; then ok; else bad "2716: $1 fails (ec=$ec, out=$out)"; fi; }
m_passes() { if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2716: $1 passes (ec=$ec, out=$out)"; fi; }
for f in '- web/src/app/storeAdmin/page.tsx' '- `web/src/app/storeAdmin/(root)/[storeId]/page.tsx` (one column)' '- web/src/actions/storeAdmin/order/update.ts' \
  '- web/src/app/storeAdmin/' '- web/src/actions/storeAdmin/**' '- web/src/app/storeAdmin' '- ./web/src/actions/storeAdmin/a.ts' \
  '- web/src/actions/storeAdmin/a.test.ts\n- web/src/actions/storeAdmin/a.ts' '- docs/a.md, web/src/actions/storeAdmin/a.ts' \
  '- web/src/app/s/[storeId]/page.tsx' '- web/src/app/shop/page.tsx' '- web/src/app/liff/page.tsx' '- web/src/app/sysAdmin/page.tsx' '- web/src/app/storeAdminHelp/page.tsx'; do
  m2716 "$f" ''
  m_fails "'$f' without a parity line"
  m2716 "$f" 'Mobile parity: paired #1234'
  m_passes "'$f' with a parity line"
done
for line in 'Mobile parity: paired #1234' 'Mobile parity: deferred #1234' 'Mobile parity: web-only (desktop report page)' 'Mobile parity: web-only (reason (nested))' \
  'Mobile parity: web-only (僅限網頁)' '- **Mobile parity:** paired #1234' '`Mobile parity: deferred #1234`' 'Mobile parity: paired #1234.'; do
  m2716 '- web/src/actions/storeAdmin/a.ts' "$line"
  m_passes "'$line'"
done
for line in 'Mobile parity:' 'Mobile parity: web-only' 'Mobile parity: web-only ()' 'Mobile parity: web-only (  )' 'Mobile parity: web-only (...)' 'Mobile parity: web-only (no end' \
  'Mobile parity: paired' 'Mobile parity: paired #NNNN' 'Mobile parity: paired 1234' 'Mobile parity: deferred' 'Mobile parity: yes #1234' \
  'Add Mobile parity: paired #1234 later.' '```\nMobile parity: paired #1234\n```'; do
  m2716 '- web/src/actions/storeAdmin/a.ts' "$line"
  m_fails "'$line'"
done
for f in '- web/src/actions/sysAdmin/a.ts' '- docs/storeAdmin/a.md' '- web/src/actions/storeAdmin/__tests__/a.ts' '- web/src/actions/storeAdmin/a.test.ts' \
  '- `web/src/app/storeAdmin/a.test.tsx`\n- web/src/app/storeAdmin/__tests__/a.test.tsx\n- web/src/lib/a.ts'; do
  m2716 "$f" ''
  m_passes "'$f' without a parity line"
done
# A Store Admin path named only under Out of scope does not count, and a non-UI action start brief is not checked.
m2716 '- docs/a.md' '## Out of scope\n- web/src/app/storeAdmin/page.tsx'
m_passes 'a Store Admin path under Out of scope'
g2434 '- web/src/actions/storeAdmin/a.ts'
g_run
m_passes 'a non-UI action start brief without a parity line'

# 2971. A brief with a Sweep: line is one same-platform batch: Size M, 15 named files, a guard test, one platform, one pattern.
sweep_ok='Sweep: replace the old spinner with the shared one\n'
guard_ok='Tests: src/tests/spinner.test.ts\n'
sweep_files() { local i; for i in $(seq 1 "$1"); do printf -- '- src/f%s.ts\\n' "$i"; done; }
s2971() { # <label> <expected message, empty to pass> ; lints the brief g2434 wrote as a start brief and as an issue body
  local mode
  for mode in '' --issue-body; do
    g_run $mode
    if [ -z "$2" ]; then
      if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok; else bad "2971: $1 ($mode) passes (ec=$ec, out=$out, err=$err)"; fi
    elif [ "$ec" -eq 1 ] && [ "$(wc -l <<<"$out" | tr -d ' ')" -eq 1 ] && [[ "$out" == *"$2"* ]]; then ok
    else bad "2971: $1 ($mode) fails with only '$2' (ec=$ec, out=$out)"; fi
  done
}
g2434 "$(sweep_files 15)- src/tests/spinner.test.ts\n- changelog.d/2971-x.md" '' "${sweep_ok}Size: M\n$guard_ok"
s2971 '15 files plus a test and a fragment, with no split warning' ''
g2434 "$(sweep_files 3)" '' "- **Sweep:** replace the old spinner with the shared one.\n**Size:** M\n$guard_ok"
s2971 'a bold Sweep: line' ''
# The five invalid shapes of #2971, each alone.
g2434 "$(sweep_files 3)" '' "${sweep_ok}Size: S\n$guard_ok"
s2971 'Size: S' 'must declare Size: M'
g2434 "$(sweep_files 16)" '' "${sweep_ok}Size: M\n$guard_ok"
s2971 '16 files' 'names 16 non-test files'
g2434 "$(sweep_files 3)" '' "${sweep_ok}Size: M\n"
s2971 'no guard test' 'needs a guard test'
g2434 '- ios/App/Spinner.txt\n- android/app/Spinner.txt' '' "${sweep_ok}Size: M\n$guard_ok"
s2971 'an iOS and Android mix' 'one platform in one repo'
for line in 'Sweep:' 'Sweep: TBD' 'Sweep: spinner' 'Sweep: replace the spinner. Also rename the button.' "${sweep_ok}Sweep: rename the save button"; do
  g2434 "$(sweep_files 3)" '' "$line\nSize: M\n$guard_ok"
  s2971 "'$line'" 'one pattern in a single sentence'
done
g2434 "$(sweep_files 3)" '' "$sweep_ok$guard_ok"
s2971 'no Size line' 'must declare Size: M'
g2434 "$(sweep_files 3)" '' "$sweep_ok${guard_ok}Size: L\n"
s2971 'Size: L' 'must declare Size: M'
for f in src/lists/ 'src/lists/**'; do
  g2434 "- $f" '' "${sweep_ok}Size: M\n$guard_ok"
  s2971 "the uncountable entry $f" 'not a folder or glob'
done
g2434 "$(sweep_files 3)" '' "${sweep_ok}Size: M\n${guard_ok}Repo: example/one\nRepo: example/two\n"
s2971 'two repos' 'one platform in one repo'
# Every Allowed files form brief-lint.sh reads is held to the file, folder and platform rules (Review of PR #2975).
s2971_form() { # <heading> <allowed lines> ; the g2434 brief with the Allowed files list under another heading
  g2434 "$2" '' "${sweep_ok}Size: M\n$guard_ok"
  sed -i.bak "s/^## Allowed files\$/$1/" "$tmp/g2434.md"
}
for head in '## Allowed files' '**Allowed files:**' 'Allowed files:'; do
  s2971_form "$head" "$(sweep_files 15)"; s2971 "15 files under '$head'" ''
  s2971_form "$head" "$(sweep_files 16)"; s2971 "16 files under '$head'" 'names 16 non-test files'
  s2971_form "$head" '- src/lists/**'; s2971 "a glob under '$head'" 'not a folder or glob'
  s2971_form "$head" '- ios/App/A.txt\n- android/app/A.txt'; s2971 "two platforms under '$head'" 'one platform in one repo'
done
g2434 '- src/{slug}.ts' '' "${sweep_ok}Size: M\n$guard_ok"
s2971 'a brace placeholder' 'not a folder or glob'
g2434 '- **src/a.ts**\n- `src/b.ts` (new)' '' "${sweep_ok}Size: M\n$guard_ok"
s2971 'bold and backtick paths' ''
# The lines after the list are not files, whatever paths they hold.
g2434 "$(sweep_files 15)" '' "Repo: example/one\nSweep: match the ios/App spinner in src/* and web/src/b.ts\nSize: M\n$guard_ok"
s2971 'Repo: and a Sweep: sentence with paths after 15 files' ''
g2434 "$(sweep_files 15)- Sweep: match the ios/App spinner in android/app\nSize: M\n$guard_ok"
s2971 'a bullet Sweep: line right after the list' ''
g2434 "$(sweep_files 3)" '' "${sweep_ok}Size: M\n${guard_ok}Repo: example/one, example/two\n"
s2971 'two repos on one line' 'one platform in one repo'
# Not every caller passes labels, so a size:M label does not stand in for the line. A size:S label beats a Size: M line.
g2434 "$(sweep_files 3)" '' "$sweep_ok$guard_ok"
g_run --issue-body --labels 'size:M,role:dev'
if [ "$ec" -eq 1 ] && [[ "$out" == *'must declare Size: M'* ]]; then ok; else bad "2971: a size:M label with no Size line fails (ec=$ec, out=$out)"; fi
g2434 "$(sweep_files 3)" '' "${sweep_ok}Size: M\n$guard_ok"
g_run --issue-body --labels 'size:S,role:dev'
if [ "$ec" -eq 1 ] && [[ "$out" == *'must declare Size: M'* ]]; then ok; else bad "2971: a size:S label fails (ec=$ec, out=$out)"; fi
# Prose or a fence that mentions Sweep: is not a sweep, and neither is a verify brief of one.
for line in '- `Sweep:` briefs must declare Size M.' 'Enforce the Sweep: lane.' '```\nSweep: TBD\n```'; do
  g2434 "- docs/a.md" '' "$line\nSize: S\n"
  s2971 "'$line' is not a Sweep line" ''
done
g2434 "$(sweep_files 3)" '' "Sweep: TBD\nVerdict: PASS head=x\n" 'Type: verify\n'
s2971 'a verify brief' ''

# 3058. Shell brace expansion in Allowed files fails and names the entry: check-issue-overlap.sh splits entries on commas.
brace_msg() { printf 'brief-lint: Allowed files uses shell brace expansion (%s); list each explicit path on its own line' "$1"; }
b3058() { # <label> <entry the message names, empty to pass> ; lints the brief in g2434.md as a start brief and as an issue body
  local mode
  for mode in '' --issue-body; do
    g_run $mode
    if [ -z "$2" ]; then
      if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "3058: $1 ($mode) passes (ec=$ec, out=$out)"; fi
    elif [ "$ec" -eq 1 ] && [ "$out" = "$(brace_msg "$2")" ]; then ok
    else bad "3058: $1 ($mode) fails naming '$2' (ec=$ec, out=$out)"; fi
  done
}
ui3058="$phone2714\nUI-MOCKUP: PASS\nSales reviewed: Yes (bot:sales-agent 2026-12-30)\nMobile parity: paired #1\n"
for f in 'web/src/app/i18n/locales/{tw,en,jp}/translation.json' 'src/{a,b}.ts' '{src,lib}/a.ts' 'docs/part{1..3}.md' 'src/{a..c}/x.ts' 'src/{a,{b,c}}.ts' \
  'locales/{tw, en, jp}/translation.json' 'src/[storeId]/{page,layout}.tsx' 'src/{slug}/{a,b}.ts'; do
  want=$f
  [ "$f" != 'src/{a,{b,c}}.ts' ] || want='{b,c}}.ts'
  for entry in "- $f" "- \`$f\` (new)" "- docs/a.md\n- $f"; do
    g2434 "$entry" '' "$ui3058"
    b3058 "'$entry'" "$want"
  done
done
for head in '\*\*Allowed files:\*\*' 'Allowed files:'; do
  g2434 '- src/{a,b}.ts'
  sed -i.bak "s/^## Allowed files\$/$head/" "$tmp/g2434.md"
  b3058 "a brace entry under '$head'" 'src/{a,b}.ts'
done
g2434 '- src/{a,b}.ts' '' '' 'Role: qa-sdet\n'
b3058 'a brace entry in an exempt role brief' 'src/{a,b}.ts'
# Explicit and bracketed paths pass, and so does a brace with no list in it.
for f in 'web/src/app/s/[storeId]/page.tsx' 'web/src/app/(dashboard)/page.tsx' 'web/src/app/(root)/[storeId]/[...slug]/page.tsx' 'web/src/app/[[...slug]]/page.tsx' \
  'locales/tw/translation.json\n- locales/en/translation.json\n- locales/jp/translation.json' 'locales/tw/translation.json, locales/en/translation.json' \
  'src/{slug}/a.ts, src/{id}/b.ts' 'docs/a.md, docs/b.md'; do
  g2434 "- $f" '' "$ui3058"
  b3058 "'$f'" ''
done
# Braces outside Allowed files are not paths.
g2434 '- docs/a.md' 'Handles locales/{tw,en,jp}/translation.json.' 'Refs: see src/{a,b}.ts\n'
b3058 'a brace list outside Allowed files' ''

# 3133, 3152. Ad-hoc scratch paths directly under $HOME outside ~/.cache/agent-team/ (including legacy ~/.claude/state/screenshots/) fail.
s3133() { # <acceptance text> [extra section]
  printf 'Refs #3133\n\n## Acceptance\n- [ ] %b\n\n%b## Out of scope\nNothing.\n\n## Allowed files\n- docs/a.md\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' \
    "$1" "${2:-}" >"$tmp/s3133.md"
}
for bad_path in '~/.r4-profile' '~/orca/briefs/task.md' '~/orca/briefs' '~/qa-run/out' '~/muggle-walk/notes' \
  '~/.local/state/qa-123' '~/.claude/state/4093-notes' '~/.claude/state/qa-run' '~/.cursor/chrome-debug' \
  '~/.claude/state/screenshots' '~/.claude/state/screenshots/repo/123/phone.png' '$HOME/.claude/state/screenshots/out.png' \
  '~/.foo-profile' '~/tmp/report.txt' '$HOME/.r4-chrome' '${HOME}/orca/briefs/b.md' '/Users/alice/qa-session'; do
  s3133 "Write artifacts to $bad_path."
  for mode in '' --issue-body; do
    set +e
    out=$(bash "$lint" $mode "$tmp/s3133.md" 2>&1); ec=$?
    set -e
    if [ "$ec" -eq 1 ] && [[ "$out" == "brief-lint: ad-hoc scratch path ($bad_path) outside ~/.cache/agent-team/"* ]] && [[ "$out" != *".claude/state/screenshots"* || "$bad_path" == *".claude/state/screenshots"* ]]; then ok
    else bad "3133: $bad_path ($mode) should fail (ec=$ec, out=$out)"; fi
  done
done
# Error message no longer lists ~/.claude/state/screenshots/ as an allowed alternative.
s3133 'Write artifacts to ~/.r4-profile.'
set +e
out=$(bash "$lint" "$tmp/s3133.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [[ "$out" != *".claude/state/screenshots"* ]]; then ok
else bad "3152: error message should not advertise retired screenshot root (ec=$ec, out=$out)"; fi
# Fenced commands and =/> prefixes are still caught.
for snippet in '```bash\nchrome --user-data-dir=~/.r4-chrome\n```' '```bash\ncat >~/orca/briefs/x.md\n```'; do
  s3133 'Run the browser.' "$snippet\n"
  set +e
  out=$(bash "$lint" "$tmp/s3133.md" 2>&1); ec=$?
  set -e
  if [ "$ec" -eq 1 ] && [[ "$out" == "brief-lint: ad-hoc scratch path ("* ]]; then ok
  else bad "3133: fenced snippet '$snippet' should fail (ec=$ec, out=$out)"; fi
done
# Canonical central scratch root and normal home paths pass.
for good_path in '~/.cache/agent-team/briefs/task.md' '~/.cache/agent-team/profiles/r4-chrome' \
  '~/.cache/agent-team/screenshots/pr.png' '~/.cache/agent-team/qa/run-1' '~/.cache/agent-team/tmp/report.txt' \
  '~/.claude/state/fleet-watch-elon.json' \
  '~/.claude/state/elon-owner-asks.md' '~/dotfiles/script/checks-local.sh' '~/projects/app' \
  '~/orca/workspaces/dotfiles/b3133'; do
  s3133 "Write artifacts to $good_path."
  set +e
  out=$(bash "$lint" "$tmp/s3133.md" 2>&1); ec=$?
  set -e
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok
  else bad "3133: $good_path should pass (ec=$ec, out=$out)"; fi
done
# Ad-hoc paths mentioned only in Problem (Context) or Out of scope do not fail.
printf 'Refs #3133\n\n## Problem\nOld notes used ~/.r4-profile and ~/orca/briefs.\n\n## Acceptance\n- [ ] Use ~/.cache/agent-team/tmp/out.txt.\n\n## Out of scope\nMigrating ~/.cursor/chrome-old.\n\n## Allowed files\n- docs/a.md\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/s3133-ctx.md"
set +e
out=$(bash "$lint" "$tmp/s3133-ctx.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "3133: context and out-of-scope paths pass (ec=$ec, out=$out)"; fi
# Inline Out of scope / Non-goals / Leave alone lines do not fail.
for inline_oos in '**Out of scope:** Migrating legacy ~/.r4-profile' '- **Out of scope:** Migrating ~/orca/briefs' '**Non-goals:** ~/qa-old' 'Leave alone: ~/.r4-profile'; do
  printf 'Refs #3133\n\n## Acceptance\n- [ ] Use ~/.cache/agent-team/tmp/out.txt.\n\n%s\n\n## Allowed files\n- docs/a.md\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "$inline_oos" >"$tmp/s3133-inline.md"
  set +e
  out=$(bash "$lint" "$tmp/s3133-inline.md" 2>&1); ec=$?
  set -e
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "3133: inline '$inline_oos' should pass (ec=$ec, out=$out)"; fi
done
# Bolded ad-hoc paths still fail with trailing ** stripped.
s3133 'Write briefs to **~/orca/briefs**.'
set +e
out=$(bash "$lint" "$tmp/s3133.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [[ "$out" == "brief-lint: ad-hoc scratch path (~/orca/briefs) outside ~/.cache/agent-team/"* ]]; then ok
else bad "3133: bolded ad-hoc path should fail cleanly (ec=$ec, out=$out)"; fi

# #3668: Layer 3 dispatch backstop for --issue-body --labels ...ready-for-agent...
write_3668() {
  local extra=${1:-} grill=${2:-fixture}
  cat >"$tmp/i3668.md" <<EOF
$extra
## Acceptance
- [ ] works cleanly

## Out of scope
Unrelated files.

## Allowed files
- docs/a.md

Grill approved: $grill

## Verify
bash script/checks-local.sh
EOF
}
run_3668() {
  local lbls=$1
  set +e
  out=$(env -u ORCA_TERMINAL_HANDLE -u ORCA_DISPATCH_ID -u WORKER_ROLE \
    ELON_APPROVALS_LEDGER="$tmp/ledger-3668.tsv" \
    bash "$lint" --issue-body --labels "$lbls" "$tmp/i3668.md" 2>&1)
  ec=$?
  set -e
}
rm -f "$tmp/ledger-3668.tsv"

# Missing Cause: fails on ready-for-agent, skipped on needs-triage
write_3668 ''
run_3668 'ready-for-agent,P2'
if [ "$ec" -eq 1 ] && [[ "$out" == *"Cause:"* ]]; then ok
else bad "3668: ready-for-agent missing Cause must fail (ec=$ec, out=$out)"; fi
run_3668 'needs-triage,P2'
if [ "$ec" -eq 0 ]; then ok
else bad "3668: needs-triage is not blocked by ready-for-agent backstop (ec=$ec, out=$out)"; fi

# Review: PASS evidence fails on ready-for-agent
write_3668 $'Cause: user-bug\nEvidence: Review: PASS note on PR #99'
run_3668 'ready-for-agent,P2'
if [ "$ec" -eq 1 ] && [[ "$out" == *"review-note"* ]]; then ok
else bad "3668: Review: PASS evidence must fail (ec=$ec, out=$out)"; fi

# P3 + Cause: accepted-spec passes (1A); P3 non-spec fails even with body-stamped Elon-approved:
write_3668 $'Cause: accepted-spec\nEvidence: docs/intent/2027-01-02-x/spec.md'
run_3668 'ready-for-agent,P3'
if [ "$ec" -eq 0 ]; then ok
else bad "3668: P3 accepted-spec (1A) must pass (ec=$ec, out=$out)"; fi

write_3668 $'Refs acme/dots#88\nCause: user-bug\nEvidence: repro in docs/a.md\nElon-approved: 2027-01-02 (fake)'
run_3668 'ready-for-agent,P3'
if [ "$ec" -eq 1 ] && [[ "$out" == *"P3"* ]]; then ok
else bad "3668: P3 with self-stamped Elon-approved must fail without ledger (ec=$ec, out=$out)"; fi

# Recording acme/dots#88 in ledger does NOT let untrusted Refs in body borrow approval without caller identity
printf 'acme/dots#88\t2027-01-02\tapproved in daily batch\n' >"$tmp/ledger-3668.tsv"
run_3668 'ready-for-agent,P3'
if [ "$ec" -eq 1 ] && [[ "$out" == *"P3"* ]]; then ok
else bad "3668: untrusted Refs in body must not borrow #88 ledger approval (ec=$ec, out=$out)"; fi

# Caller-supplied BRIEF_LINT_REPO/BRIEF_LINT_ISSUE for another issue (#99) still fails
set +e
out=$(env -u ORCA_TERMINAL_HANDLE -u ORCA_DISPATCH_ID -u WORKER_ROLE \
  BRIEF_LINT_REPO="acme/dots" BRIEF_LINT_ISSUE="99" \
  ELON_APPROVALS_LEDGER="$tmp/ledger-3668.tsv" \
  bash "$lint" --issue-body --labels 'ready-for-agent,P3' "$tmp/i3668.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [[ "$out" == *"P3"* ]]; then ok
else bad "3668: #99 must not borrow #88 ledger approval (ec=$ec, out=$out)"; fi

# Caller-supplied BRIEF_LINT_REPO/BRIEF_LINT_ISSUE matching ledger entry #88 passes Layer 3 backstop
set +e
out=$(env -u ORCA_TERMINAL_HANDLE -u ORCA_DISPATCH_ID -u WORKER_ROLE \
  BRIEF_LINT_REPO="acme/dots" BRIEF_LINT_ISSUE="88" \
  ELON_APPROVALS_LEDGER="$tmp/ledger-3668.tsv" \
  bash "$lint" --issue-body --labels 'ready-for-agent,P3' "$tmp/i3668.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 0 ]; then ok
else bad "3668: P3 with caller-verified ledger entry #88 must pass Layer 3 (ec=$ec, out=$out)"; fi

# Canned main-red / red-gate / rework briefs are exempt from intake backstop
for canned in 'main-red auto-file rule (coordinator)' 'red-gate auto-file rule (coordinator)' 'fleet-watch rework of PR #7'; do
  write_3668 '' "$canned"
  run_3668 'ready-for-agent,P1'
  if [ "$ec" -eq 0 ]; then ok
  else bad "3668: canned brief '$canned' must be exempt (ec=$ec, out=$out)"; fi
done

# #3678: Complete, literal test paths in Allowed files for Type: build briefs.
write_3678() { # <allowed> [oos] [head_extra] [acc_item] [mid_extra]
  printf '%b## Acceptance\n- [ ] %s\n\n## Out of scope\n%b\n\n## Allowed files\n%b\n\n%bGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' \
    "${3:-Refs #3678\nType: build\nTests: script/tests/tool.test.sh\n\n}" \
    "${4:-Invalid input is rejected cleanly.}" \
    "${2:-Unrelated files.}" \
    "$1" \
    "${5:-}" >"$tmp/i3678.md"
}
run_3678() { # [extra brief-lint args...]
  set +e
  out=$(bash "$lint" "$@" "$tmp/i3678.md" 2>"$tmp/i3678.err")
  ec=$?
  err=$(cat "$tmp/i3678.err")
  set -e
}

# 1A: Vague test placeholders in Allowed files fail on Type: build (both start brief and --issue-body).
for vague in \
  '- web/src/lib/cart.ts\n- Matching unit tests' \
  '- web/src/lib/cart.ts\n- corresponding unit tests' \
  '- web/src/lib/cart.ts\n- related tests' \
  '- web/src/lib/cart.ts\n- co-located tests' \
  '- web/src/lib/cart.ts\n- Unit tests for cart' \
  '- web/src/lib/cart.ts (and matching unit tests)' \
  '- web/src/lib/__tests__/cart.test.ts (plus related tests)'; do
  write_3678 "$vague"
  run_3678
  if [ "$ec" -eq 1 ] && [[ "$out" == *"brief-lint: Allowed files contains vague test placeholder"* ]]; then ok
  else bad "3678: vague placeholder '$vague' must fail (ec=$ec, out=$out)"; fi
  run_3678 --issue-body
  if [ "$ec" -eq 1 ] && [[ "$out" == *"brief-lint: Allowed files contains vague test placeholder"* ]]; then ok
  else bad "3678: vague placeholder '$vague' (--issue-body) must fail (ec=$ec, out=$out)"; fi
done
# Inline Allowed files with vague placeholder also fails.
printf 'Refs #3678\nType: build\nTests: src/app.test.ts\n\n## Acceptance\n- [ ] Invalid input rejected.\n\n## Out of scope\nNothing.\n\nAllowed files: src/app.ts, matching unit tests\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/i3678.md"
run_3678
if [ "$ec" -eq 1 ] && [[ "$out" == *"vague test placeholder"* ]]; then ok
else bad "3678: inline vague placeholder must fail (ec=$ec, out=$out)"; fi
# Literal test file with a descriptive parenthetical note passes cleanly.
write_3678 '- web/src/lib/cart.ts\n- `web/src/lib/__tests__/cart.test.ts` (update existing unit tests)'
run_3678
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: literal test file with parenthetical description must pass (ec=$ec, out=$out, err=$err)"; fi

# 1B: Bare test directories and globs fail on Type: build.
for bdir in \
  '__tests__/' \
  'web/src/lib/__tests__/' \
  'web/src/lib/__tests__' \
  'ux-invariants/' \
  'web/e2e/regression/ux-invariants/' \
  'web/e2e/regression/ux-invariants' \
  'script/tests/' \
  'web/e2e/' \
  'web/src/lib/__tests__/*.test.ts' \
  'web/e2e/regression/ux-invariants/*.spec.ts'; do
  write_3678 "- web/src/lib/cart.ts\n- $bdir"
  run_3678
  if [ "$ec" -eq 1 ] && [[ "$out" == *"brief-lint: Allowed files contains bare test directory or glob ($bdir)"* ]]; then ok
  else bad "3678: bare test dir '$bdir' must fail (ec=$ec, out=$out)"; fi
done
# Malformed (unnumbered / sequential) ux-invariants filenames fail.
for bad_ux in 'web/e2e/regression/ux-invariants/cart-bug.spec.ts' 'web/e2e/regression/ux-invariants/01-cart.spec.ts'; do
  write_3678 "- web/src/lib/cart.ts\n- $bad_ux"
  run_3678
  if [ "$ec" -eq 1 ] && [[ "$out" == *"brief-lint: Allowed files has malformed ux-invariants path ($bad_ux)"* ]]; then ok
  else bad "3678: malformed ux-invariants path '$bad_ux' must fail (ec=$ec, out=$out)"; fi
done

# 1C: ux-<other-issue>-*.spec.ts mismatch vs exact match vs missing issue number warning.
write_3678 '- web/src/lib/cart.ts\n- web/e2e/regression/ux-invariants/ux-9999-cart.spec.ts'
run_3678
if [ "$ec" -eq 1 ] && [[ "$out" == *"mismatched UX scar test web/e2e/regression/ux-invariants/ux-9999-cart.spec.ts for issue #3678"* ]]; then ok
else bad "3678: mismatched ux-<other>-*.spec.ts with Refs #3678 must fail (ec=$ec, out=$out)"; fi

write_3678 '- web/src/lib/cart.ts\n- web/e2e/regression/ux-invariants/ux-3678-cart.spec.ts'
run_3678
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: matching ux-3678-cart.spec.ts must pass quietly (ec=$ec, out=$out, err=$err)"; fi

# --issue-body with --issue 3678 refuses ux-9999 and accepts ux-3678.
write_3678 '- web/src/lib/cart.ts\n- web/e2e/regression/ux-invariants/ux-9999-cart.spec.ts' 'Unrelated files.' 'Type: build\nTests: web/e2e/regression/ux-invariants/ux-9999-cart.spec.ts\n\n'
run_3678 --issue-body --issue 3678
if [ "$ec" -eq 1 ] && [[ "$out" == *"for issue #3678"* ]]; then ok
else bad "3678: --issue 3678 must refuse ux-9999-cart.spec.ts (ec=$ec, out=$out)"; fi

write_3678 '- web/src/lib/cart.ts\n- web/e2e/regression/ux-invariants/ux-3678-cart.spec.ts' 'Unrelated files.' 'Type: build\nTests: web/e2e/regression/ux-invariants/ux-3678-cart.spec.ts\n\n'
run_3678 --issue-body --issue 3678
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: --issue 3678 must accept ux-3678-cart.spec.ts quietly (ec=$ec, out=$out, err=$err)"; fi

# --issue-body with no --issue and no Refs: warns on stderr for single ux-<N>-*.spec.ts, fails on conflicting ux-<A>- vs ux-<B>-.
run_3678 --issue-body
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [[ "$err" == *"brief-lint: warning: Allowed files names web/e2e/regression/ux-invariants/ux-3678-cart.spec.ts with no issue number passed"* ]]; then ok
else bad "3678: ux-3678 without issue number should warn on stderr (ec=$ec, out=$out, err=$err)"; fi

write_3678 '- web/e2e/regression/ux-invariants/ux-3678-a.spec.ts\n- web/e2e/regression/ux-invariants/ux-9999-b.spec.ts' 'Unrelated files.' 'Type: build\nTests: web/e2e/regression/ux-invariants/ux-3678-a.spec.ts\n\n'
run_3678 --issue-body
if [ "$ec" -eq 1 ] && [[ "$out" == *"mixes multiple UX scar test issue numbers"* ]]; then ok
else bad "3678: conflicting ux issue numbers without Refs must fail (ec=$ec, out=$out)"; fi

# 2: Real-code missing co-located test discovery when <repo_dir> is provided.
repo3678="$tmp/repo-3678"
mkdir -p "$repo3678/web/src/lib/__tests__" "$repo3678/script/tests" "$repo3678/py/tests" \
  "$repo3678/web/e2e/regression/ux-invariants" "$repo3678/docs"
: >"$repo3678/script/checks-local.sh"
: >"$repo3678/web/src/lib/cart.ts"
: >"$repo3678/web/src/lib/__tests__/cart.test.ts"
: >"$repo3678/web/src/lib/tax.ts"
: >"$repo3678/web/src/lib/tax.test.ts"
: >"$repo3678/script/tool.sh"
: >"$repo3678/script/tests/tool.test.sh"
: >"$repo3678/script/sibling.sh"
: >"$repo3678/script/sibling.test.sh"
: >"$repo3678/py/calc.py"
: >"$repo3678/py/test_calc.py"
: >"$repo3678/py/dash-mod.py"
: >"$repo3678/py/tests/test_dash_mod.py"
: >"$repo3678/web/e2e/regression/ux-invariants/ux-1111-existing.spec.ts"
: >"$repo3678/docs/guide.md"

run_3678_repo() { # [extra brief-lint args...]
  set +e
  out=$(bash "$lint" "$@" "$tmp/i3678.md" "$repo3678" 2>"$tmp/i3678.err")
  ec=$?
  err=$(cat "$tmp/i3678.err")
  set -e
}

for pair in \
  'web/src/lib/cart.ts|web/src/lib/__tests__/cart.test.ts' \
  'web/src/lib/tax.ts|web/src/lib/tax.test.ts' \
  'script/tool.sh|script/tests/tool.test.sh' \
  'script/sibling.sh|script/sibling.test.sh' \
  'py/calc.py|py/test_calc.py' \
  'py/dash-mod.py|py/tests/test_dash_mod.py'; do
  src_f=${pair%%|*}
  tst_f=${pair#*|}
  # Missing co-located test fails naming the exact missing test path.
  write_3678 "- $src_f"
  run_3678_repo
  if [ "$ec" -eq 1 ] && [[ "$out" == *"brief-lint: missing co-located test(s) in Allowed files for $src_f: $tst_f"* ]]; then ok
  else bad "3678: missing co-located test '$tst_f' for '$src_f' must fail (ec=$ec, out=$out)"; fi
  # Listing the co-located test in Allowed files passes cleanly.
  write_3678 "- $src_f\n- $tst_f"
  run_3678_repo
  if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "3678: listing '$tst_f' with '$src_f' must pass (ec=$ec, out=$out, err=$err)"; fi
  # Explicitly naming the co-located test under Out of scope exempts it cleanly.
  write_3678 "- $src_f" "- \`$tst_f\` (covered separately)"
  run_3678_repo
  if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "3678: excluding '$tst_f' in Out of scope must pass (ec=$ec, out=$out, err=$err)"; fi
done

# --repo <dir> also runs co-located test discovery without a positional repo_dir.
write_3678 '- web/src/lib/cart.ts'
run_3678 --repo "$repo3678"
if [ "$ec" -eq 1 ] && [[ "$out" == *"web/src/lib/__tests__/cart.test.ts"* ]]; then ok
else bad "3678: --repo <dir> must run co-located test discovery (ec=$ec, out=$out)"; fi

# Mentioning a missing co-located test only under ## Scope (not ## Out of scope) does NOT exempt it.
write_3678 '- web/src/lib/cart.ts' 'Unrelated files.' 'Refs #3678\nType: build\nTests: script/tests/tool.test.sh\n\n## Scope\n- Touch cart.ts (do not forget web/src/lib/__tests__/cart.test.ts).\n\n'
run_3678_repo
if [ "$ec" -eq 1 ] && [[ "$out" == *"web/src/lib/__tests__/cart.test.ts"* ]]; then ok
else bad "3678: ## Scope mention must not exempt missing co-located test (ec=$ec, out=$out)"; fi

# Existing ux-<old>-*.spec.ts on disk in <repo_dir> is allowed when edited under another issue number.
write_3678 '- web/src/lib/cart.ts\n- web/src/lib/__tests__/cart.test.ts\n- web/e2e/regression/ux-invariants/ux-1111-existing.spec.ts'
run_3678_repo
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: pre-existing ux-1111-existing.spec.ts on disk must pass (ec=$ec, out=$out, err=$err)"; fi

# Docs-only brief and brand-new (non-existent) source file pass cleanly against <repo_dir>.
write_3678 '- docs/guide.md\n- web/src/lib/brand-new.ts'
run_3678_repo
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: docs-only and new source file without co-located tests must pass (ec=$ec, out=$out, err=$err)"; fi

# 3: Negative paths: Type: verify, Type: rule/guide, Type: rework, and exempt roles pass unchanged.
cat >"$tmp/i3678.md" <<'EOF'
Refs #3678
Type: verify

## Acceptance
- [ ] Post Verdict via script/post-verdict.sh.

## Out of scope
Merging.

## Allowed files
- web/src/lib/cart.ts
- Matching unit tests
- __tests__/

## Verify
`bash script/checks-local.sh`
EOF
run_3678_repo
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: Type: verify must pass unchanged (ec=$ec, out=$out, err=$err)"; fi

cat >"$tmp/i3678.md" <<'EOF'
Refs #3678
Type: rule/guide

## Acceptance
- [ ] Builder and verifier both run `rg -n 'old wording'`.

## Out of scope
Other files.

## Allowed files
- web/src/lib/cart.ts
- Matching unit tests
- ux-invariants/

## Verify
`bash script/checks-local.sh`
EOF
run_3678_repo
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: Type: rule/guide must pass unchanged (ec=$ec, out=$out, err=$err)"; fi

cat >"$tmp/i3678.md" <<'EOF'
Refs #3678
Type: rework

## Acceptance
- [ ] Apply Verdict at https://github.com/mingster/dotfiles/pull/1#issuecomment-99
- [ ] Add Self-check in PR body.

## Out of scope
Other files.

## Allowed files
- web/src/lib/cart.ts

## Verify
`bash script/checks-local.sh`
EOF
run_3678_repo
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3678: Type: rework must pass unchanged (ec=$ec, out=$out, err=$err)"; fi

# #3682: Mandatory UI-MOCKUP: PASS for new intent App UI build briefs (refusing UX reviewed: exempt bypass).
intent_ui_msg='brief-lint: intent App UI brief requires UI-MOCKUP: PASS (UX reviewed: exempt cannot bypass a new intent mockup)'
write_3682() { # <head_extra> <context_sec> <allowed> <ux_line> [oos]
  printf 'Refs #3682\nType: build\nTests: web/src/app/__tests__/page.test.tsx\nSimulator: no\nMobile parity: paired #1\n%b%b\n%b## Acceptance\n- [ ] Renders cleanly at 390x844.\n\n## Out of scope\n%b\n\n## Allowed files\n%b\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' \
    "$1" \
    "$4" \
    "$2" \
    "${5:-Unrelated files.}" \
    "$3" >"$tmp/i3682.md"
}
run_3682() { # [extra brief-lint args...]
  set +e
  out=$(bash "$lint" "$@" "$tmp/i3682.md" 2>"$tmp/i3682.err")
  ec=$?
  err=$(cat "$tmp/i3682.err")
  set -e
}

# Positive rejection: docs/intent/ referenced in Refs, Context, Evidence, or Allowed files + App UI file without UI-MOCKUP: PASS.
for ux_bad in \
  '' \
  'UX reviewed: exempt (1-line layout fix)' \
  'UX reviewed: Yes (ux-uat 2027-01-02)' \
  'UI-MOCKUP: PASS+TWEAKS' \
  'UI-MOCKUP: REVISE' \
  '- [ ] UI-MOCKUP: PASS' \
  '```\nUI-MOCKUP: PASS\n```'; do
  # 1) docs/intent/ in Refs/Evidence header
  write_3682 'Cause: accepted-spec\nEvidence: docs/intent/2027-01-02-checkout/spec.md\n' '' '- web/src/app/checkout/page.tsx' "$ux_bad"
  run_3682
  if [ "$ec" -eq 1 ] && [ "$out" = "$intent_ui_msg" ]; then ok
  else bad "3682: Evidence docs/intent/ + App UI with '$ux_bad' must fail (ec=$ec, out=$out)"; fi
  run_3682 --issue-body --labels 'ready-for-agent,role:dev'
  if [ "$ec" -eq 1 ] && [ "$out" = "$intent_ui_msg" ]; then ok
  else bad "3682: --issue-body ready-for-agent,role:dev with '$ux_bad' must fail (ec=$ec, out=$out)"; fi
done

# docs/intent/ in Refs line, ## Context section, and ## Allowed files (including Web, iOS, Android UI files).
write_3682 'Refs: docs/intent/2027-01-02-checkout/intent.md\n' '' '- web/src/components/CartCard.tsx' 'UX reviewed: exempt (minor card)'
run_3682
if [ "$ec" -eq 1 ] && [ "$out" = "$intent_ui_msg" ]; then ok
else bad "3682: Refs docs/intent/ + Web component with UX reviewed: exempt must fail (ec=$ec, out=$out)"; fi

write_3682 '' '## Context\nImplements `docs/intent/2027-01-02-checkout/spec.md`.\n\n' '- ios/App/CheckoutView.swift' 'UX reviewed: exempt (native view)'
run_3682
if [ "$ec" -eq 1 ] && [ "$out" = "$intent_ui_msg" ]; then ok
else bad "3682: Context docs/intent/ + iOS View with UX reviewed: exempt must fail (ec=$ec, out=$out)"; fi

write_3682 '' '' '- docs/intent/2027-01-02-checkout/spec.md\n- app/src/main/ui/CheckoutScreen.kt' 'UX reviewed: exempt (compose screen)'
run_3682
if [ "$ec" -eq 1 ] && printf '%s\n' "$out" | grep -Fxq "$intent_ui_msg"; then ok
else bad "3682: Allowed files docs/intent/ + Android Screen with UX reviewed: exempt must fail (ec=$ec, out=$out)"; fi

# Positive acceptance: intent App UI build briefs WITH UI-MOCKUP: PASS pass cleanly.
for ux_ok in 'UI-MOCKUP: PASS' '- **UI-MOCKUP:** PASS' '- `UI-MOCKUP: PASS` (fileServer/sales/checkout.html)'; do
  write_3682 'Cause: accepted-spec\nEvidence: docs/intent/2027-01-02-checkout/spec.md\n' '## Context\nSee docs/intent/2027-01-02-checkout/spec.md.\n\n' '- web/src/app/checkout/page.tsx' "$ux_ok"
  run_3682
  if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "3682: intent App UI with '$ux_ok' must pass (ec=$ec, out=$out, err=$err)"; fi
  run_3682 --issue-body --labels 'ready-for-agent,role:dev'
  if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "3682: --issue-body intent App UI with '$ux_ok' must pass (ec=$ec, out=$out, err=$err)"; fi
done

# Negative path 1: non-intent UI bugfix briefs with UX reviewed: exempt (<reason>) continue to pass cleanly.
write_3682 'Cause: user-bug\nEvidence: repro in #100\n' '## Context\nFixes button alignment bug reported in #100.\n\n' '- web/src/app/checkout/page.tsx' 'UX reviewed: exempt (1-line layout bugfix)'
run_3682
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3682: non-intent UI bugfix with UX reviewed: exempt must pass (ec=$ec, out=$out, err=$err)"; fi
run_3682 --issue-body --labels 'ready-for-agent,role:dev'
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3682: --issue-body non-intent UI bugfix with UX reviewed: exempt must pass (ec=$ec, out=$out, err=$err)"; fi

# Negative path 2: docs/intent/ mentioned ONLY under Out of scope (or code fence) does NOT trigger the intent gate.
write_3682 'Cause: user-bug\nEvidence: repro in #100\n' '' '- web/src/app/checkout/page.tsx' 'UX reviewed: exempt (1-line bugfix)' '- Do not modify docs/intent/2026-12-01-old/spec.md.'
run_3682
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3682: docs/intent/ only under Out of scope must not trigger intent gate (ec=$ec, out=$out, err=$err)"; fi

write_3682 'Cause: user-bug\nEvidence: repro in #100\n' '## Context\n```text\ndocs/intent/2026-12-01-example/spec.md\n```\n\n' '- web/src/app/checkout/page.tsx' 'UX reviewed: exempt (1-line bugfix)'
run_3682
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3682: docs/intent/ only inside code fence must not trigger intent gate (ec=$ec, out=$out, err=$err)"; fi

# Negative path 3: non-UI docs/intent/ backend briefs without App UI files pass cleanly without UI-MOCKUP: PASS.
for backend_f in 'web/src/actions/checkout/create.ts' 'web/src/app/api/orders/route.ts' 'web/src/lib/pricing.ts' 'ios/App/CheckoutService.swift' 'app/src/main/CheckoutRepo.kt'; do
  write_3682 'Cause: accepted-spec\nEvidence: docs/intent/2027-01-02-checkout/spec.md\n' '## Context\nBackend work for docs/intent/2027-01-02-checkout/spec.md.\n\n' "- $backend_f" ''
  run_3682
  if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
  else bad "3682: non-UI intent backend brief ($backend_f) must pass without UI-MOCKUP: PASS (ec=$ec, out=$out, err=$err)"; fi
done

# Negative path 4: needs-triage issue body with docs/intent/ + App UI is not prematurely blocked before ux-uat review.
write_3682 'Cause: accepted-spec\nEvidence: docs/intent/2027-01-02-checkout/spec.md\n' '' '- web/src/app/checkout/page.tsx' ''
run_3682 --issue-body --labels 'needs-triage,role:dev'
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then ok
else bad "3682: needs-triage intent UI issue body must not fail prematurely (ec=$ec, out=$out, err=$err)"; fi

echo "brief-lint: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
