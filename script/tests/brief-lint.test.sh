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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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
- lib/foo.sh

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

# 1324. The dotfiles coordinator brief template passes the lint as written.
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
warn_case lf warn '- .claude/hooks/guard-bash.py'
warn_case crlf warn '- .claude/settings.json' "$tmp" crlf
warn_case comma warn 'lib/a.sh, .claude/hooks/x.py, docs/b.md'
warn_case backtick warn '- `.claude/hooks/x.py` and `lib/a.sh`'
warn_case template warn '- templates/agent-team/.claude/hooks/guard.py'
warn_case normal quiet '- lib/brief-lint.sh\n- docs/agents/team-reference.md\n- changelog.d/1-x.md'
mkdir -p "$tmp/globdir" && : >"$tmp/globdir/AGENTS.md"
warn_case glob quiet '- *.md' "$tmp/globdir"
{ sed -n '1,/^## Verify/p' "$tmp/refs-base.md" | sed '$d'; printf 'Allowed files: lib/a.sh, .claude/settings.json\n\n'; sed -n '/^## Verify/,$p' "$tmp/refs-base.md"; } >"$tmp/allowed-inline.md"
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
- lib/foo.sh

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
extra_brief "$tmp/inst-mention.md" '## Problem\nThe `install-fleet-automations.sh` fix is #1838, and `setup-*.sh` or `install.sh` stay as they are.\n\n## Allowed files\n- lib/setup-orca.sh\n- install.sh'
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
extra_brief "$tmp/ui-ok.md" '## Allowed files\n- web/src/app/(store)/page.tsx\n\n## Phone\n- [ ] Screenshot the page at 390x844 with the Orca browser.'
lint_case "UI brief with a 390x844 step passes" "$tmp/ui-ok.md" 0 ""
extra_brief "$tmp/ui-not.md" '## Allowed files\n- lib/brief-lint.sh\n- docs/agents/team-reference.md'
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
  printf 'Refs #1886\n\n## Acceptance\n- [ ] `%s` and - %s, `x`\n\n## Allowed files\n- lib/foo.sh\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "$2" "$2" >"$1"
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
- lib/foo.sh

Grill approved: fixture

## Verify
Run bash script/tests/brief-lint.test.sh.

Side effects: none.
EOF
rs_out=$(timeout 5 bash "$lint" "$tmp/rstart.md" "$tmp/inst-repo" 2>&1); rs_ec=$?
if [ "$rs_ec" -eq 0 ] && [ -z "$rs_out" ]; then ok; else bad "multi-backtick installer line should lint in under 5s with no output (ec=$rs_ec, out=$rs_out)"; fi

# 1996. A Verify that runs bun test without --isolate or --parallel warns once on stderr; the exit code stays 0.
bun_brief() { # <out> <verify line> [<section>]
  printf 'Refs #1996\n\n## Acceptance\n- [ ] Done, and a malformed input is rejected.\n\n## Out of scope\nNothing.\n\n## Allowed files\n- lib/foo.sh\n\nGrill approved: fixture\n\n## Verify\n%s\n\n`bash script/checks-local.sh`\n' "$2" >"$1"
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
printf 'Refs #1996\n\nRun `bun test src/a` by hand.\n\n## Acceptance\n- [ ] `bun test src/a` passes.\n\n## Out of scope\nNothing.\n\n## Allowed files\n- lib/foo.sh\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/bun-outside.md"
bun_o=$(bash "$lint" "$tmp/bun-outside.md" 2>&1); bun_e=$?
if [ "$bun_e" -eq 0 ] && [ -z "$bun_o" ]; then ok; else bad "bun test outside Verify should not warn (ec=$bun_e, out=$bun_o)"; fi

# 2246. A Size: S brief naming more than 3 non-test files in Allowed files warns on stderr; the exit code stays 0.
size_brief() { # <out> <allowed files line>
  printf 'Refs #2246\n\nSize: S. Priority: P2.\n\n## Acceptance\n- [ ] Done, and a malformed input is rejected.\n\n## Out of scope\nNothing.\n\n## Allowed files\n%s\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "$2" >"$1"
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
r_row A1 0 '' "## Allowed files\n- lib/foo.sh\n\n$g"
r_row A2 0 '' "**Allowed files:** lib/foo.sh\n$g"
r_row A3 0 '' "**Allowed files:**\n- lib/foo.sh\n\n$g"
r_row A4 1 "$r_af" "$g\n**Allowed files:**"
r_row A5 0 '' "Allowed files: lib/foo.sh\n$g"
r_row A6 1 "$r_af" "$g"
r_row A7 1 "$r_af" "**Allowed files:**\nPriority: P2\n- lib/foo.sh\n$g"
r_row A8 1 "$r_af" "- **Allowed files / scope boundaries:** lib/foo.sh\n$g"
r_row A9 1 "$r_af" "$fence\n## Allowed files\n- lib/foo.sh\n$fence\n$g"

# Value grammar (build, no Role, ## Allowed files heading, Grill approved: owner).
r_row V1 0 '' "## Allowed files\n- lib/foo.sh\n\n$g"
r_row V2 0 '' "## Allowed files\n- docs/\n\n$g"
r_row V3 1 "$r_af" "## Allowed files\nTBD\n\n$g"
r_row V4 1 "$r_af" "## Allowed files\nTODO.\n\n$g"
r_row V5 1 "$r_af" "## Allowed files\nthe files this PR already changes.\n\n$g"
r_row V6 0 '' "## Allowed files\n- None of web/; only lib/x.sh\n\n$g"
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
r_row N8 0 '' "Type: rework\n$vurl\n## Acceptance\n- [ ] Self-check in the PR body\n## Allowed files\n- lib/foo.sh"
r_row N9 1 "$r_af" "Type: verify" 'bash script/checks-local.sh, then post it with script/post-verdict.sh'

# Grill approved (build, no Role, ## Allowed files with - lib/foo.sh).
af='## Allowed files\n- lib/foo.sh\n'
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
r_brief "$tmp/r-I2.md" "## Allowed files\n- lib/foo.sh\n\n$g" no-refs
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
  printf 'Refs #2369\n\n%s\n\n## Acceptance\n- [ ] Done, and a malformed input is rejected.\n\n## Out of scope\nNothing.\n\n## Allowed files\n%s\n%b\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "${3:-}" "$1" "$2" >"$tmp/d2369.md"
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

# 2434. Issue-creation guardrails: size:L with ready-for-agent, broad Allowed files roots, more than 8 files, and the
# negative-path Acceptance item for script, parser, guard and auth work. Each rejection has a matching passing twin.
set +e
g_brief() { # <out> <allowed block, printf %b> <acceptance bullet> [extra header lines, printf %b]
  printf '%bRefs #2434\n\n## Acceptance\n- [ ] %s\n\n## Out of scope\nNothing.\n\n## Allowed files\n%b\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' \
    "${4:-}" "$3" "$2" >"$1"
}
g_case() { # <label> <file> <want ec> <want substring, or empty for no stdout> [--issue-body]
  local o e
  o=$(bash "$lint" ${5:+"$5"} "$2" 2>/dev/null); e=$?
  if [ "$e" -ne "$3" ]; then bad "2434 $1: want exit $3, got $e ($o)"; return; fi
  if [ -z "$4" ]; then
    if [ -z "$o" ]; then ok; else bad "2434 $1: want no output, got: $o"; fi
  elif [[ "$o" == *"$4"* ]]; then ok; else bad "2434 $1: want [$4], got: $o"; fi
}
neg='A malformed input is rejected with exit 1.'
plain='Done.'

# size:L must not be ready-for-agent (issue body only).
g_brief "$tmp/g-l-ready.md" '- lib/a.sh' "$plain" 'Labels: size:L, ready-for-agent\n\n'
g_case 'size:L + ready-for-agent fails the issue body' "$tmp/g-l-ready.md" 1 'size:L cannot be ready-for-agent' --issue-body
g_brief "$tmp/g-l-line.md" '- lib/a.sh' "$plain" 'Size: L\nLabels: ready-for-agent\n\n'
g_case 'a Size: L line with ready-for-agent fails' "$tmp/g-l-line.md" 1 'size:L cannot be ready-for-agent' --issue-body
g_brief "$tmp/g-l-triage.md" '- lib/a.sh' "$plain" 'Labels: size:L, needs-triage\n\n'
g_case 'size:L + needs-triage passes' "$tmp/g-l-triage.md" 0 '' --issue-body
g_brief "$tmp/g-l-track.md" '- lib/a.sh' "$plain" 'Labels: size:L, tracking\n\n'
g_case 'size:L + tracking passes' "$tmp/g-l-track.md" 0 '' --issue-body
g_brief "$tmp/g-m-ready.md" '- lib/a.sh' "$plain" 'Labels: size:M, ready-for-agent\n\n'
g_case 'size:M + ready-for-agent passes' "$tmp/g-m-ready.md" 0 '' --issue-body
g_brief "$tmp/g-large-word.md" '- lib/a.sh' "$plain" 'Labels: size:large-ish, ready-for-agent\n\n'
g_case 'size:large-ish is not size:L' "$tmp/g-large-word.md" 0 '' --issue-body
g_case 'a start brief is not an issue body, so labels do not fail it' "$tmp/g-l-ready.md" 0 ''
printf 'Labels: size:L, ready-for-agent\n' >"$tmp/g-l-fenced.md"
g_brief "$tmp/g-l-fenced.md" '- lib/a.sh' "$plain" '```\nLabels: size:L, ready-for-agent\n```\n\n'
g_case 'a Labels line inside a fence is ignored' "$tmp/g-l-fenced.md" 0 '' --issue-body

# Broad catch-all roots in Allowed files.
for broad in 'changelog.d/' 'web/src/actions/' 'web/src/lib/' 'script/' 'script/*' 'changelog.d/**' './script/'; do
  g_brief "$tmp/g-broad.md" "- $broad\n- docs/x.md" "$plain"
  g_case "broad root $broad fails" "$tmp/g-broad.md" 1 "Allowed files names broad root"
done
g_brief "$tmp/g-broad-inline.md" '' "$neg"
printf 'Refs #1\n\n## Acceptance\n- [ ] %s\n\n## Out of scope\nNothing.\n\nAllowed files: script/, lib/a.sh\n\nGrill approved: fixture\n\n## Verify\n`bash script/checks-local.sh`\n' "$neg" >"$tmp/g-broad-inline.md"
g_case 'a broad root on an inline Allowed files line fails' "$tmp/g-broad-inline.md" 1 'broad root script/'
g_brief "$tmp/g-concrete.md" '- changelog.d/2434-x.md\n- script/tests/\n- web/src/lib/money.ts\n- docs/agents/' "$neg"
g_case 'concrete files and a feature folder pass' "$tmp/g-concrete.md" 0 ''
g_brief "$tmp/g-broad-fence.md" '- lib/a.sh' "$plain" '```\n## Allowed files\n- script/\n```\n\n'
g_case 'a broad root inside a fence is ignored' "$tmp/g-broad-fence.md" 0 ''

# More than 8 non-test Allowed files warns (exit stays 0); 8 does not.
nine='- lib/a1.sh\n- lib/a2.sh\n- lib/a3.sh\n- lib/a4.sh\n- lib/a5.sh\n- lib/a6.sh\n- lib/a7.sh\n- lib/a8.sh\n- lib/a9.sh'
g_brief "$tmp/g-nine.md" "$nine" "$plain"
w_out=$(bash "$lint" "$tmp/g-nine.md" 2>&1 >/dev/null); w_ec=$?
if [ "$w_ec" -eq 0 ] && [[ "$w_out" == *'warning: Allowed files names 9 non-test files'* ]]; then ok; else bad "2434 nine files should warn, exit 0 (ec=$w_ec, $w_out)"; fi
g_brief "$tmp/g-eight.md" "${nine%\\n- lib/a9.sh}" "$plain"
w_out=$(bash "$lint" "$tmp/g-eight.md" 2>&1); w_ec=$?
if [ "$w_ec" -eq 0 ] && [ -z "$w_out" ]; then ok; else bad "2434 eight files should be quiet (ec=$w_ec, $w_out)"; fi
g_brief "$tmp/g-nine-tests.md" "${nine%\\n- lib/a9.sh}\n- tests/t1.test.sh\n- changelog.d/1-x.md" "$plain"
w_out=$(bash "$lint" "$tmp/g-nine-tests.md" 2>&1 >/dev/null)
if [[ "$w_out" == *'names 9 non-test files'* ]]; then bad "2434 tests and changelog fragments must not count: $w_out"; else ok; fi

# Script, parser, guard and auth work needs a negative-path Acceptance item.
for touched in 'script/foo.sh' 'bin/tool' 'src/auth/login.ts' 'lib/security.py' 'script/check-docs.sh' 'lib/check-links.py' 'lib/plain.py'; do
  g_brief "$tmp/g-neg.md" "- $touched" "$plain"
  case "$touched" in
    lib/plain.py) g_case "no negative item on $touched passes (not a guarded path)" "$tmp/g-neg.md" 0 '' ;;
    *) g_case "no negative item on $touched fails" "$tmp/g-neg.md" 1 'missing negative-path test criterion' ;;
  esac
  g_brief "$tmp/g-neg-ok.md" "- $touched" "$neg"
  g_case "negative item on $touched passes" "$tmp/g-neg-ok.md" 0 ''
done
for word in 'It rejects bad input.' 'Refuses a missing file.' 'Fails closed on a parse error.' 'Exits non-zero when empty.' 'Invalid flags print usage.' 'One negative test per guard.' 'The failure path is covered.'; do
  g_brief "$tmp/g-neg-word.md" '- script/foo.sh' "$word"
  g_case "negative wording [$word] counts" "$tmp/g-neg-word.md" 0 ''
done
g_brief "$tmp/g-neg-md.md" '- docs/agents/security.md\n- README.md' "$plain"
g_case 'a docs only brief is not a script change' "$tmp/g-neg-md.md" 0 ''
g_brief "$tmp/g-neg-author.md" '- lib/author.ts' "$plain"
g_case 'author.ts is not auth' "$tmp/g-neg-author.md" 0 ''
g_brief "$tmp/g-neg-issue.md" '- script/foo.sh' "$plain"
g_case 'the negative item is also needed on an issue body' "$tmp/g-neg-issue.md" 1 'missing negative-path test criterion' --issue-body
printf 'Refs #1\nRole: qa-sdet\nType: verify\n\n## Acceptance\n- [ ] Verdict posted.\n\n## Out of scope\nNothing.\n\n## Allowed files\n- script/foo.sh\n\nGrill approved: fixture\n\n## Verify\nbash script/post-verdict.sh; GitHub Checks are green\n' >"$tmp/g-neg-verify.md"
g_case 'a verify brief needs no negative item' "$tmp/g-neg-verify.md" 0 '' 
g_brief "$tmp/g-neg-oos.md" '- script/foo.sh' "$plain"
sed -i.bak 's/^Nothing\.$/Rejects nothing here./' "$tmp/g-neg-oos.md"
g_case 'a negative word under Out of scope does not count' "$tmp/g-neg-oos.md" 1 'missing negative-path test criterion'
g_brief "$tmp/g-machine.md" '- script/\n- .github/' "$plain"
sed -i.bak 's/^Grill approved: fixture$/Grill approved: red-gate auto-file rule (coordinator)/' "$tmp/g-machine.md"
g_case 'a machine filed issue keeps its script/ scope' "$tmp/g-machine.md" 0 ''

# Malformed input: an empty file, a file with only a CR, and a missing file are handled without a crash.
: >"$tmp/g-empty.md"
g_case 'an empty brief lists what is missing' "$tmp/g-empty.md" 1 'brief-lint: missing Acceptance'
printf '\r\n' >"$tmp/g-cr.md"
g_case 'a CR only brief lists what is missing' "$tmp/g-cr.md" 1 'brief-lint: missing Allowed files'
g_brief "$tmp/g-crlf.md" '- script/foo.sh' "$neg"
sed -i.bak 's/$/\r/' "$tmp/g-crlf.md"
g_case 'a CRLF brief with a negative item passes' "$tmp/g-crlf.md" 0 ''
bash "$lint" "$tmp/g-none.md" >/dev/null 2>&1; e=$?
if [ "$e" -eq 2 ]; then ok; else bad "2434 a missing file exits 2, got $e"; fi

echo "brief-lint: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
