#!/usr/bin/env bash
# Verify .gitignore ignores dated/report scratch notes in .agents/claude/notes/ without hiding tracked notes or unrelated files.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
pass=0
fail=0

is_ignored() {
  git -C "$root" -c core.excludesFile=/dev/null check-ignore --no-index -q -- "$1"
}

assert_ignored() {
  local path=$1
  if is_ignored "$path"; then
    pass=$((pass + 1))
    echo "ok   ignored: $path"
  else
    fail=$((fail + 1))
    echo "FAIL expected ignored: $path" >&2
  fi
}

assert_not_ignored() {
  local path=$1
  if is_ignored "$path"; then
    fail=$((fail + 1))
    echo "FAIL expected not ignored: $path" >&2
  else
    pass=$((pass + 1))
    echo "ok   not ignored: $path"
  fi
}

assert_tracked() {
  local path=$1
  if git -C "$root" ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then
    pass=$((pass + 1))
    echo "ok   tracked: $path"
  else
    fail=$((fail + 1))
    echo "FAIL expected tracked: $path" >&2
  fi
}

# Positive cases: dated scratch notes, report notes, and existing PR review copies.
assert_ignored ".agents/claude/notes/2026-12-30-sample.md"
assert_ignored ".agents/claude/notes/2026-12-30-16404-ios-publish-report.md"
assert_ignored ".agents/claude/notes/2025-01-01-debug.md"
assert_ignored ".agents/claude/notes/ios-publish-report.md"
assert_ignored ".agents/claude/notes/pr123-review.md"

# Negative cases: untracked files outside .agents/claude/notes/ and undated topic notes.
assert_not_ignored "script/untracked.tmp"
assert_not_ignored "2026-12-30-outside.md"
assert_not_ignored "docs/2026-12-30-report.md"
assert_not_ignored ".agents/claude/notes/new-topic.md"

# Existing tracked topic notes remain tracked and are not matched by ignore rules.
for tracked_note in \
  .agents/claude/notes/README.md \
  .agents/claude/notes/git.md \
  .agents/claude/notes/next-safe-action.md \
  .agents/claude/notes/nextjs.md \
  .agents/claude/notes/orca-gaps.md \
  .agents/claude/notes/prisma.md \
  .agents/claude/notes/stack.md; do
  assert_tracked "$tracked_note"
  assert_not_ignored "$tracked_note"
done

echo "test_notes_gitignore: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
