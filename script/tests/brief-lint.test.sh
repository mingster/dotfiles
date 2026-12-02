#!/usr/bin/env bash
# Tests for script/brief-lint.sh: each missing part, a full brief passes, and the T8 brief passes.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
- [ ] New script/brief-lint.sh <file> checks all required sections.

## Out of scope
Docs prose and unrelated scripts.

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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
- Plain bullet item under acceptance.

## Out of scope
Nothing else.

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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
Prose without a list item.

## Out of scope
Unrelated files.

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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
- [ ] Checks pass.

## Out of scope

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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
- [ ] Checks pass.

## Out of scope
Unrelated files.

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
Grill approved: owner

## Allowed files
- script/example.sh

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
Grill approved: owner

## Allowed files
- script/example.sh

## Agent Brief
**Acceptance criteria:**
- [ ] it is fixed

**Out of scope:**
- other files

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
Grill approved: owner

## Allowed files
- script/example.sh
**Acceptance criteria:**
**Done condition:**
- not an acceptance item
**Out of scope:**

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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
- [ ] Verify runs the workflow's checks.

## Out of scope
Unrelated files.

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
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run script/checks-local.sh" ]; then ok; else bad "Verify without checks-local.sh (ec=$ec, out=$out)"; fi

# 968. Finish is not the author's to write: a brief with no Finish passes, builder or not.
cat >"$tmp/no-finish.md" <<'EOF'
Refs dotfiles#717
Grill approved: owner

## Allowed files
- script/example.sh
Role: fullstack-dev.

## Acceptance
- [ ] Checks pass.

## Out of scope
Unrelated files.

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
Grill approved: owner

## Allowed files
- script/example.sh
Rework owner/app PR #4 head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

## Acceptance
- [ ] the failing check passes

## Out of scope
files outside this PR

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
Grill approved: owner

## Allowed files
- script/example.sh

Role: qa-sdet. Verify this open PR.

## Acceptance
- [ ] a Verdict for this head is posted

## Out of scope
Merging.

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
Grill approved: owner

## Allowed files
- script/example.sh
Type: build
Tests: script/tests/x.test.sh

## Acceptance
- [ ] The script exits 0.

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "Type build passes" "$tmp/type-build.md" 0 ""

cat >"$tmp/type-verify.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: verify

## Acceptance
- [ ] A Verdict is posted for the head with script/post-verdict.sh.

## Out of scope
Merging.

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
Grill approved: owner

## Allowed files
- script/example.sh
Type: script

## Acceptance
- [ ] The script exits 0.

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "unknown Type is refused" "$tmp/type-unknown.md" 1 "brief-lint: unknown brief type"

cat >"$tmp/type-two.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: build
Type: verify

## Acceptance
- [ ] The script exits 0.

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "two Type lines are refused" "$tmp/type-two.md" 1 "brief-lint: brief has more than one Type"

cat >"$tmp/rule.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: rule/guide change

## Acceptance
- [ ] Builder and verifier both run `rg -n 'old wording'`.

## Out of scope
Do not run `rg -n 'somewhere else'`.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide change with one search command passes" "$tmp/rule.md" 0 ""

cat >"$tmp/rule-short.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: rule/guide

## Acceptance
- [ ] Builder runs `rg -n 'old wording'`.
- [ ] Verifier runs `rg -n 'old wording'`.

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide repeated command is one command" "$tmp/rule-short.md" 0 ""

cat >"$tmp/rule-git-grep.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: rule/guide change

## Acceptance
- [ ] The old wording is gone.

## Out of scope
Unrelated files.

## Verify
Builder and verifier both run this:
git grep -n 'old wording'
bash script/checks-local.sh
EOF
lint_exact "rule/guide bare git grep line passes" "$tmp/rule-git-grep.md" 0 ""

cat >"$tmp/rule-none.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: rule/guide change

## Acceptance
- [ ] Builder and verifier both run the search.

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide without a search command" "$tmp/rule-none.md" 1 "brief-lint: rule/guide brief must name one search command for the builder and the verifier"

cat >"$tmp/rule-two.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: rule/guide change

## Acceptance
- [ ] Builder and verifier both run `rg -n 'one'` and `rg -n 'two'`.

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide with two search commands" "$tmp/rule-two.md" 1 "brief-lint: rule/guide brief must name one search command for the builder and the verifier"

cat >"$tmp/rule-builder.md" <<'EOF'
Refs dotfiles#1026

## Allowed files
- script/example.sh
Type: rule/guide change

## Acceptance
- [ ] Builder runs `rg -n 'old wording'`.

## Out of scope
Unrelated files.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rule/guide search command without the verifier" "$tmp/rule-builder.md" 1 "brief-lint: rule/guide brief must name one search command for the builder and the verifier"

cat >"$tmp/rework.md" <<'EOF'
Refs dotfiles#1027

## Allowed files
- script/example.sh
Type: rework

## Acceptance
- [ ] Apply the Verdict at https://github.com/mingster/dotfiles/pull/12#issuecomment-99
- [ ] Put a Self-check section in the PR body with the command and its output.

## Out of scope
files outside this PR

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework with Verdict link and Self-check passes" "$tmp/rework.md" 0 ""

cat >"$tmp/rework-nolink.md" <<'EOF'
Refs dotfiles#1027

## Allowed files
- script/example.sh
Type: rework

## Acceptance
- [ ] Read the Verdict and fix the listed items.
- [ ] Put a Self-check section in the PR body with the command and its output.

## Out of scope
files outside this PR

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework without a Verdict link" "$tmp/rework-nolink.md" 1 "brief-lint: rework brief must link the Verdict"

cat >"$tmp/rework-noself.md" <<'EOF'
Refs dotfiles#1027

## Allowed files
- script/example.sh
Type: rework

## Acceptance
- [ ] Apply the Verdict at https://github.com/mingster/dotfiles/pull/12#issuecomment-99

## Out of scope
files outside this PR

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework without a Self-check" "$tmp/rework-noself.md" 1 "brief-lint: rework brief must require a Self-check"

cat >"$tmp/rework-neither.md" <<'EOF'
Refs dotfiles#1027

## Allowed files
- script/example.sh
Type: rework

## Acceptance
- [ ] the failing check passes

## Out of scope
files outside this PR

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "rework without Verdict link or Self-check" "$tmp/rework-neither.md" 1 $'brief-lint: rework brief must link the Verdict\nbrief-lint: rework brief must require a Self-check'

# qa-sdet with green GitHub Checks does not need checks-local.sh. A builder brief still does.
cat >"$tmp/qa-green.md" <<'EOF'
Refs dotfiles#1031
Grill approved: owner

## Allowed files
- script/example.sh
Role: qa-sdet. Verify the head.

## Acceptance
- [ ] a Verdict is posted

## Out of scope
Merging.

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
Grill approved: owner

## Allowed files
- script/example.sh
Role: fullstack-dev.

## Acceptance
- [ ] the check passes

## Out of scope
Other files.

## Verify
GitHub Checks are green at this head.
EOF
set +e
out=$(bash "$lint" "$tmp/builder-green.md" 2>&1)
ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run script/checks-local.sh" ]; then ok; else bad "builder still needs checks-local.sh (ec=$ec, out=$out)"; fi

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
Grill approved: owner

## Allowed files
- script/example.sh

## Scope
Only docs prose under docs/.
Leave alone: changelog.d/ history.

## Acceptance
- [ ] All checks pass.

## Verify
Run bash script/checks-local.sh.
EOF
lint_exact "Scope heading with Leave alone satisfies Out of scope" "$tmp/scope-heading.md" 0 ""

cat >"$tmp/allowed-files.md" <<'EOF'
Refs owner/app#7889
Grill approved: owner

## Allowed files
- web/src/actions/

## Machine-checkable contract
- **Allowed files / scope boundaries:** `web/src/actions/` only; do not touch unrelated pages.

## Acceptance criteria
- [ ] New action passes contract tests.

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
if [ "$ec" -eq 1 ] && [ "$out" = "brief-lint: Verify must run script/checks-local.sh" ]; then ok; else bad "repo with checks-local.sh still needs it (ec=$ec, out=$out)"; fi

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
warn_case comma warn 'script/a.sh, .claude/hooks/x.py, docs/b.md'
warn_case backtick warn '- `.claude/hooks/x.py` and `script/a.sh`'
warn_case template warn '- templates/agent-team/.claude/hooks/guard.py'
warn_case normal quiet '- script/brief-lint.sh\n- docs/agents/team-reference.md\n- changelog.d/*'
mkdir -p "$tmp/globdir" && : >"$tmp/globdir/AGENTS.md"
warn_case glob quiet '- *.md' "$tmp/globdir"
{ sed -n '1,/^## Verify/p' "$tmp/refs-base.md" | sed '$d'; printf 'Allowed files: script/a.sh, .claude/settings.json\n\n'; sed -n '/^## Verify/,$p' "$tmp/refs-base.md"; } >"$tmp/allowed-inline.md"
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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
- [ ] Checks pass.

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
extra_brief "$tmp/inst-mention.md" '## Problem\nThe `install-fleet-automations.sh` fix is #1838, and `setup-*.sh` or `install.sh` stay as they are.\n\n## Allowed files\n- script/setup-orca.sh\n- install.sh'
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
extra_brief "$tmp/ui-not.md" '## Allowed files\n- script/brief-lint.sh\n- docs/agents/team-reference.md'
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
spec2 = importlib.util.spec_from_file_location('red_gate', sys.argv[1].replace('fleet-watch.py', 'red-gate.py'))
rg = importlib.util.module_from_spec(spec2)
spec2.loader.exec_module(rg)
red_gate = rg.issue_body('lint', 'infra: boom')
main_red = fw.main_red_issue_body('1', 'https://github.com/x/y/actions/runs/1', 'Tests')
tier0 = fw.tier0_audit_issue_body([dict(pr, mergeCommit={'oid': 'b' * 40}, body='Builder: agent=claude model=sonnet')], repo)
texts = {
    'verifier': fw.build_babysit_spec(repo, pr, 'verifier', ('claude', 'sonnet'), root),
    'fixer': fw.build_babysit_spec(repo, pr, 'fix', ('claude', 'sonnet'), root),
    'rework': spec_of(fw.build_rework_start_command(config, repo, pr)),
    'issue-main-red': spec_of(fw.build_issue_start_command(config, repo, {'number': 9, 'body': main_red})),
    'issue-tier0': spec_of(fw.build_issue_start_command(config, repo, {'number': 10, 'body': tier0})),
    'issue-red-gate': spec_of(fw.build_issue_start_command(config, repo, {'number': 11, 'body': red_gate})),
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
if [ "$fw_ec" -eq 0 ] && [ "$n_fw" -eq 6 ] && [ -z "$fw_failed" ]; then ok; else bad "fleet-watch generated briefs should pass the new rules (python=$fw_ec, n=$n_fw, failed:$fw_failed)"; fi

# 1886. Multibyte text lints the same as its ASCII twin under a UTF-8 locale (BSD awk died with towc).
mb_twin() { # <out> <phrase>
  printf 'Refs #1886\nGrill approved: owner\n\n## Allowed files\n- script/example.sh\n\n## Acceptance\n- [ ] `%s` and - %s, `x`\n\n## Verify\n`bash script/checks-local.sh`\n' "$2" "$2" >"$1"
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
Grill approved: owner

## Allowed files
- script/example.sh

## Acceptance
- [ ] A test in `bin/run-privacy-journal-export.test.sh` with `PATH` `/usr/bin:/bin` and a fake `runuser` only under a sbin dir fails on main, then run `bash script/setup-demo.sh --dry-run`.

## Out of scope
Nothing else.

## Verify
Run bash script/tests/brief-lint.test.sh.

Side effects: none.
EOF
rs_out=$(timeout 5 bash "$lint" "$tmp/rstart.md" "$tmp/inst-repo" 2>&1); rs_ec=$?
if [ "$rs_ec" -eq 0 ] && [ -z "$rs_out" ]; then ok; else bad "multi-backtick installer line should lint in under 5s with no output (ec=$rs_ec, out=$rs_out)"; fi

# 1996. A Verify that runs bun test without --isolate or --parallel warns once on stderr; the exit code stays 0.
bun_brief() { # <out> <verify line> [<section>]
  printf 'Refs #1996\nGrill approved: owner\n\n## Allowed files\n- script/example.sh\n\n## Acceptance\n- [ ] Done.\n\n## Out of scope\nNothing.\n\n## Verify\n%s\n\n`bash script/checks-local.sh`\n' "$2" >"$1"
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
printf 'Refs #1996\nGrill approved: owner\n\n## Allowed files\n- script/example.sh\n\nRun `bun test src/a` by hand.\n\n## Acceptance\n- [ ] `bun test src/a` passes.\n\n## Out of scope\nNothing.\n\n## Verify\n`bash script/checks-local.sh`\n' >"$tmp/bun-outside.md"
bun_o=$(bash "$lint" "$tmp/bun-outside.md" 2>&1); bun_e=$?
if [ "$bun_e" -eq 0 ] && [ -z "$bun_o" ]; then ok; else bad "bun test outside Verify should not warn (ec=$bun_e, out=$bun_o)"; fi

# 2246. A Size: S brief naming more than 3 non-test files in Allowed files warns on stderr; the exit code stays 0.
size_brief() { # <out> <allowed files line>
  printf 'Refs #2246\nGrill approved: owner\n\nSize: S. Priority: P2.\n\n## Acceptance\n- [ ] Done.\n\n## Out of scope\nNothing.\n\n## Allowed files\n%s\n\n## Verify\n`bash script/checks-local.sh`\n' "$2" >"$1"
}
size_brief "$tmp/size-over.md" 'docs/agents/labels.md, templates/agent-team/docs/agents/architect-pm-work.md, script/brief-lint.sh, script/extra.sh, script/tests/brief-lint.test.sh, changelog.d/2246-size-split-rule.md'
size_out=$(bash "$lint" "$tmp/size-over.md" 2>&1 >/dev/null); size_ec=$?
size_stdout=$(bash "$lint" "$tmp/size-over.md" 2>/dev/null)
if [ "$size_ec" -eq 0 ] && [ -z "$size_stdout" ] && [ "$(printf '%s\n' "$size_out" | grep -c '^brief-lint: warning: Size S brief')" -eq 1 ]; then ok; else bad "size:S brief over 3 non-test files should warn once on stderr, exit 0 (ec=$size_ec, stdout=$size_stdout, stderr=$size_out)"; fi
size_brief "$tmp/size-ok.md" 'docs/agents/labels.md, script/brief-lint.sh, script/brief-lint-helper.md, script/tests/brief-lint.test.sh, changelog.d/2246-size-split-rule.md'
size_ok_out=$(bash "$lint" "$tmp/size-ok.md" 2>&1); size_ok_ec=$?
if [ "$size_ok_ec" -eq 0 ] && [ -z "$size_ok_out" ]; then ok; else bad "size:S brief with 3 non-test files plus tests and a changelog fragment should not warn (ec=$size_ok_ec, out=$size_ok_out)"; fi

# 2277. Allowed files and Grill approved. Bodies are built from a base that passes, then one part is removed.
base_2277() { # <out> <extra header lines, printf %b> <allowed block, printf %b>
  printf 'Refs #2277\n%b\n## Acceptance\n- [ ] Done. Self-check shown.\n\n## Out of scope\nNothing.\n\n%b\n## Verify\n`bash script/checks-local.sh`\n' "$2" "$3" >"$1"
}
GA='## Allowed files\n- script/foo.sh\n'
NONE_MSG='brief-lint: Allowed files must name files; None is accepted only in verify, qa-sdet, release-manager and architect-pm briefs'
base_2277 "$tmp/g-ok.md" 'Grill approved: owner\n' "$GA"
lint_exact "2277: build brief with both lines passes" "$tmp/g-ok.md" 0 ""
base_2277 "$tmp/g2.md" 'Grill approved: owner\n' ''
lint_exact "2277: no Allowed files" "$tmp/g2.md" 1 "brief-lint: missing Allowed files"
base_2277 "$tmp/g3.md" '' "$GA"
lint_exact "2277: no Grill approved" "$tmp/g3.md" 1 "brief-lint: missing Grill approved"
base_2277 "$tmp/g4.md" '' ''
lint_exact "2277: both missing prints both" "$tmp/g4.md" 1 "$(printf 'brief-lint: missing Allowed files\nbrief-lint: missing Grill approved')"
base_2277 "$tmp/g4b.md" 'Grill approved:\n' "$GA"
lint_exact "2277: empty Grill approved is missing" "$tmp/g4b.md" 1 "brief-lint: missing Grill approved"
base_2277 "$tmp/g5.md" 'Type: build\nTests: script/tests/brief-lint.test.sh\nGrill approved: owner\n' "$GA"
lint_exact "2277: Type build with both lines passes" "$tmp/g5.md" 0 ""
base_2277 "$tmp/g5b.md" 'Grill approved: owner\n' '## Allowed files\n\n'
lint_exact "2277: empty Allowed files section is missing" "$tmp/g5b.md" 1 "brief-lint: missing Allowed files"
# A bare bold label with the list on the lines below must pass, like the owner-path parser reads it.
base_2277 "$tmp/g6.md" '' '**Allowed files:**\n- script/foo.sh\n\nGrill approved: owner\n'
lint_exact "2277: bare bold Allowed files label with a list passes" "$tmp/g6.md" 0 ""
base_2277 "$tmp/g6b.md" 'Grill approved: owner\n' '**Allowed files:**\n'
lint_exact "2277: bare bold Allowed files label with no list fails" "$tmp/g6b.md" 1 "brief-lint: missing Allowed files"
base_2277 "$tmp/g6c.md" 'Grill approved: owner\n' '**Allowed files:**\n\n- script/foo.sh\n'
lint_exact "2277: a blank line ends a bare label, so the later list does not count" "$tmp/g6c.md" 1 "brief-lint: missing Allowed files"
base_2277 "$tmp/g7.md" 'Grill approved: owner\n' 'Allowed files: script/a.sh, script/b.sh\n'
lint_exact "2277: inline Allowed files line passes" "$tmp/g7.md" 0 ""
base_2277 "$tmp/g7b.md" 'Grill approved: owner\n' '**Allowed files:** script/a.sh\n'
lint_exact "2277: inline bold Allowed files passes" "$tmp/g7b.md" 0 ""
base_2277 "$tmp/g8.md" 'Grill approved: owner\n' '## Allowed files\nNone\n'
lint_exact "2277: None is refused on a build brief" "$tmp/g8.md" 1 "$NONE_MSG"
base_2277 "$tmp/g8b.md" 'Grill approved: owner\n' '## Allowed files\n- None of web/; only script/x.sh\n'
lint_exact "2277: None of web/ followed by a file is a file list" "$tmp/g8b.md" 0 ""
# Verify briefs and exempt roles: the section is needed, None passes, no Grill line.
base_2277 "$tmp/v1.md" 'Type: verify\nPost it with script/post-verdict.sh.\n' '## Allowed files\nNone\n'
lint_exact "2277: verify brief with None passes" "$tmp/v1.md" 0 ""
base_2277 "$tmp/v2.md" 'Type: verify\nPost it with script/post-verdict.sh.\n' ''
lint_exact "2277: verify brief with no Allowed files section fails" "$tmp/v2.md" 1 "brief-lint: missing Allowed files"
for role in qa-sdet release-manager architect-pm; do
  base_2277 "$tmp/role-$role.md" "Role: $role. Do the unit.\n" '## Allowed files\nNone\n'
  lint_exact "2277: Role $role with None and no Grill passes" "$tmp/role-$role.md" 0 ""
  base_2277 "$tmp/role-$role-no.md" "Role: $role. Do the unit.\n" ''
  lint_exact "2277: Role $role with no section fails" "$tmp/role-$role-no.md" 1 "brief-lint: missing Allowed files"
done
base_2277 "$tmp/fd.md" 'Role: fullstack-dev. Do the unit.\n' '## Allowed files\nNone\n'
lint_exact "2277: Role fullstack-dev is not exempt" "$tmp/fd.md" 1 "$(printf '%s\nbrief-lint: missing Grill approved' "$NONE_MSG")"
# Rework and rule/guide: Allowed files needed, None refused, no Grill line.
RW='Type: rework\nVerdict: https://github.com/o/r/pull/1#issuecomment-1\n'
base_2277 "$tmp/r1.md" "$RW" "$GA"
lint_exact "2277: rework brief with Allowed files and no Grill passes" "$tmp/r1.md" 0 ""
base_2277 "$tmp/r2.md" "$RW" ''
lint_exact "2277: rework brief without Allowed files fails" "$tmp/r2.md" 1 "brief-lint: missing Allowed files"
base_2277 "$tmp/r3.md" "$RW" '## Allowed files\nNone\n'
lint_exact "2277: rework brief with None fails" "$tmp/r3.md" 1 "$NONE_MSG"
RG='Type: rule/guide\nBuilder and verifier both run `rg foo docs`.\n'
base_2277 "$tmp/rg1.md" "$RG" "$GA"
lint_exact "2277: rule/guide brief with Allowed files and no Grill passes" "$tmp/rg1.md" 0 ""
base_2277 "$tmp/rg2.md" "$RG" '## Allowed files\nNone\n'
lint_exact "2277: rule/guide brief with None fails" "$tmp/rg2.md" 1 "$NONE_MSG"
# An exempt Role never lets a rework or rule/guide brief use None.
base_2277 "$tmp/rx1.md" "Role: architect-pm. Do the unit.\n$RW" '## Allowed files\nNone\n'
lint_exact "2277: rework brief with Role architect-pm and None fails" "$tmp/rx1.md" 1 "$NONE_MSG"
base_2277 "$tmp/rx2.md" "Role: qa-sdet. Do the unit.\n$RG" '## Allowed files\nNone\n'
lint_exact "2277: rule/guide brief with Role qa-sdet and None fails" "$tmp/rx2.md" 1 "$NONE_MSG"
# --issue-body applies the same checks.
set +e
out=$(bash "$lint" --issue-body "$tmp/g4.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 1 ] && [ "$out" = "$(printf 'brief-lint: missing Allowed files\nbrief-lint: missing Grill approved')" ]; then ok; else bad "2277: --issue-body applies the same checks (ec=$ec, out=$out)"; fi
set +e
out=$(bash "$lint" --issue-body "$tmp/g6.md" 2>&1); ec=$?
set -e
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then ok; else bad "2277: --issue-body passes the bare bold label (ec=$ec, out=$out)"; fi
# fleet-watch turns a body that lacks both lines into the joined reason text.
cat >"$tmp/fw_joined.py" <<'PY'
import importlib.util
import sys
spec = importlib.util.spec_from_file_location('fleet_watch', sys.argv[1])
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
print('brief_lint: missing %s' % ' and '.join(fw.brief_lint_missing(sys.argv[2])))
PY
fwj=$(FLEET_WATCH_LOG_PATH="$tmp/fleet-watch-test.log" python3 "$tmp/fw_joined.py" "$here/../fleet-watch.py" "$tmp/g4.md")
if [ "$fwj" = "brief_lint: missing Allowed files and Grill approved" ]; then ok; else bad "2277: fleet-watch brief_lint_missing joined text (got: $fwj)"; fi

echo "brief-lint: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
