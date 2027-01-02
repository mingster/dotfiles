#!/usr/bin/env bash
# Fail-first tests for /no-prose Batch 3 gates: R19 (post-verdict + ship),
# R22 (check-intent-roots + check-ux-scar wired into head-checks),
# R23 (check-muggle-report wired into muggle-walk-close),
# R24 (check-store-release-walk + check-approval-preflight) (#3183).
set -uo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/ship-fixture.sh disable=SC1091
. "$here/tests/lib/ship-fixture.sh"

# Save fixture paths from ship-fixture.sh (mf_setup already ran and cd'd into $MF_REPO).
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
cleanup_all() {
  chmod -R u+rwx "$work" 2>/dev/null || true
  rm -rf "$work" "$so_dir" 2>/dev/null || true
  mf_teardown
}
trap cleanup_all EXIT

expect_fail() {
  local label=$1 needle=$2 rc=$3 out=$4
  if [ "$rc" -ne 0 ] && { [ -z "$needle" ] || grep -Fq -- "$needle" <<<"$out"; }; then
    ok "$label"
  else
    bad "$label" "expected rc!=0 with [$needle], got rc=$rc out=$out"
  fi
}

expect_pass() {
  local label=$1 needle=$2 rc=$3 out=$4
  if [ "$rc" -eq 0 ] && { [ -z "$needle" ] || grep -Fq -- "$needle" <<<"$out"; }; then
    ok "$label"
  else
    bad "$label" "expected rc=0 with [$needle], got rc=$rc out=$out"
  fi
}

# ==============================================================================
# R19a: post-verdict.sh fails closed when Checks: reports Unchecked paths:
#       unless --notes explicitly covers every unchecked path.
# ==============================================================================
r19_pr() { # <num> <branch>
  mf_pr_add "$1" "$2" "Body" "script/r19-$1.sh"
  local h
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$1.json")
  mf_self_review "$1" "$h"
  set_checks "$1" "$green_checks"
  printf '%s' "$h"
}

h1=$(r19_pr 9101 feat-r19-unchecked)
gh pr comment 9101 --repo example/repo --body $'Checks: PASS head='"$h1"$'\n\nUnchecked paths: jellyfin/Thing.cs, roku/main.brs\n\nResult: exit 0' >/dev/null
before=$(jq '.comments | length' "$MF_GH_DIR/pr-9101.json")

out=$(bash "$here/post-verdict.sh" --repo example/repo --pr 9101 --result PASS --head "$h1" --verifier ctx_verify --author ctx_author --agent claude --model opus 2>&1); rc=$?
expect_fail "R19a: post-verdict refuses PASS when Unchecked paths has no --notes" "Unchecked paths" "$rc" "$out"
if [ "$(jq '.comments | length' "$MF_GH_DIR/pr-9101.json")" = "$before" ]; then
  ok "R19a: refused PASS posts no comment"
else
  bad "R19a: refused PASS posts no comment" "comment count changed"
fi

out=$(bash "$here/post-verdict.sh" --repo example/repo --pr 9101 --result PASS --head "$h1" --verifier ctx_verify --author ctx_author --agent claude --model opus --notes "Checked jellyfin/Thing.cs by hand." 2>&1); rc=$?
expect_fail "R19a: post-verdict refuses PASS when --notes misses one unchecked path" "roku/main.brs" "$rc" "$out"

out=$(bash "$here/post-verdict.sh" --repo example/repo --pr 9101 --result FAIL --head "$h1" --verifier ctx_verify --author ctx_author --agent claude --model opus --command "bash test.sh" --notes "- [ ] fix parser" 2>&1); rc=$?
expect_pass "R19a: post-verdict allows FAIL without covering unchecked paths" "posted FAIL" "$rc" "$out"

out=$(bash "$here/post-verdict.sh" --repo example/repo --pr 9101 --result PASS --head "$h1" --verifier ctx_verify --author ctx_author --agent claude --model opus --notes "Verified jellyfin/Thing.cs and roku/main.brs manually." 2>&1); rc=$?
expect_pass "R19a: post-verdict accepts PASS when --notes covers every unchecked path" "posted PASS" "$rc" "$out"

# Unchecked path with parenthetical reason in Checks receipt.
h2=$(r19_pr 9102 feat-r19-unchecked-reason)
gh pr comment 9102 --repo example/repo --body $'Checks: PASS head='"$h2"$'\n\nUnchecked paths: web/e2e/a.spec.ts (Playwright browser unavailable; rerun on browser host)\n' >/dev/null
out=$(bash "$here/post-verdict.sh" --repo example/repo --pr 9102 --result PASS --head "$h2" --verifier ctx_verify --author ctx_author --agent claude --model opus --notes "Looks good." 2>&1); rc=$?
expect_fail "R19a: post-verdict refuses PASS when parenthetical unchecked path is omitted" "web/e2e/a.spec.ts" "$rc" "$out"

out=$(bash "$here/post-verdict.sh" --repo example/repo --pr 9102 --result PASS --head "$h2" --verifier ctx_verify --author ctx_author --agent claude --model opus --notes "Ran web/e2e/a.spec.ts on browser host: 3 pass." 2>&1); rc=$?
expect_pass "R19a: post-verdict accepts PASS when parenthetical unchecked path is named in --notes" "posted PASS" "$rc" "$out"

# Newer Checks comment at the same head without Unchecked paths clears the earlier unchecked list.
h3=$(r19_pr 9103 feat-r19-unchecked-cleared)
gh pr comment 9103 --repo example/repo --body $'Checks: PASS head='"$h3"$'\n\nUnchecked paths: web/e2e/b.spec.ts\n' >/dev/null
gh pr comment 9103 --repo example/repo --body $'Checks: PASS head='"$h3"$'\n\nResult: exit 0\n' >/dev/null
out=$(bash "$here/post-verdict.sh" --repo example/repo --pr 9103 --result PASS --head "$h3" --verifier ctx_verify --author ctx_author --agent claude --model opus 2>&1); rc=$?
expect_pass "R19a: newer Checks at same head without Unchecked paths requires no notes" "posted PASS" "$rc" "$out"

# ==============================================================================
# R19b: ship.sh fails closed on PASS+NOTES unless later PR comment(s) address
#       each note line with 'verified safe: <evidence>' or '#<issue>'.
# ==============================================================================
h4=$(r19_pr 9104 feat-r19-notes-uncovered)
gh pr comment 9104 --repo example/repo --body "verified safe: posted before verdict should not count" >/dev/null
gh pr comment 9104 --repo example/repo --body "Verdict: PASS+NOTES head=$h4 verifier=ctx_verifier author=ctx_author agent=claude model=opus
Command: bash test.sh

- Check retry backoff under load
- Follow up on error copy wording" >/dev/null
run_ship --repo example/repo --pr 9104
expect_fail "R19b: ship refuses PASS+NOTES when no later comment addresses notes" "PASS+NOTES" "$SHIP_RC" "$SHIP_OUT"

gh pr comment 9104 --repo example/repo --body "Looked at both notes, seems fine." >/dev/null
run_ship --repo example/repo --pr 9104
expect_fail "R19b: ship refuses PASS+NOTES when later comment has only prose" "PASS+NOTES" "$SHIP_RC" "$SHIP_OUT"

gh pr comment 9104 --repo example/repo --body "verified safe:   " >/dev/null
run_ship --repo example/repo --pr 9104
expect_fail "R19b: ship refuses PASS+NOTES when verified safe has no evidence" "PASS+NOTES" "$SHIP_RC" "$SHIP_OUT"

gh pr comment 9104 --repo example/repo --body "Checks: PASS head=$h4
blocked by red gate #999" >/dev/null
run_ship --repo example/repo --pr 9104
expect_fail "R19b: ship ignores Checks receipt comments when counting addressed notes" "PASS+NOTES" "$SHIP_RC" "$SHIP_OUT"

gh pr comment 9104 --repo example/repo --body "- retry backoff: verified safe: bounded to 3 attempts in unit test" >/dev/null
run_ship --repo example/repo --pr 9104
expect_fail "R19b: ship refuses PASS+NOTES when only 1 of 2 notes is addressed" "PASS+NOTES" "$SHIP_RC" "$SHIP_OUT"

# Minimized comment must not count toward addressing notes.
gh pr comment 9104 --repo example/repo --body "- error copy: tracked in #3199" >/dev/null
min_idx=$(( $(jq '.comments | length' "$MF_GH_DIR/pr-9104.json") - 1 ))
mf_comment_flag 9104 "$min_idx" minimized true
run_ship --repo example/repo --pr 9104
expect_fail "R19b: ship ignores minimized comment addressing note" "PASS+NOTES" "$SHIP_RC" "$SHIP_OUT"

# Posting an active comment addressing the second note allows ship to merge.
gh pr comment 9104 --repo example/repo --body "- error copy: tracked in #3199" >/dev/null
run_ship --repo example/repo --pr 9104
expect_pass "R19b: ship merges PASS+NOTES once every note is addressed with verified safe or #issue" "shipped PR 9104" "$SHIP_RC" "$SHIP_OUT"

# secops-finops PASS+NOTES with note lines is also enforced.
printf 'Secops: required\n' > "$so_dir/issue-9105.txt"
mf_pr_add 9105 feat-r19-secops-notes "Closes #9105" "script/r19-9105.sh"
h5=$(jq -r .headRefOid "$MF_GH_DIR/pr-9105.json")
mf_self_review 9105 "$h5"; set_checks 9105 "$green_checks"
post_verdict 9105 PASS "$h5"
gh pr comment 9105 --repo example/repo --body "Verdict: PASS+NOTES head=$h5 verifier=ctx_secops author=ctx_author agent=claude model=opus role=secops-finops

- Confirm idempotency key length limit" >/dev/null
run_ship --repo example/repo --pr 9105
expect_fail "R19b: ship refuses secops PASS+NOTES with unaddressed note" "PASS+NOTES" "$SHIP_RC" "$SHIP_OUT"
gh pr comment 9105 --repo example/repo --body "verified safe: idempotency key is capped at 64 chars in schema" >/dev/null
run_ship --repo example/repo --pr 9105
expect_pass "R19b: ship merges secops PASS+NOTES once addressed" "shipped PR 9105" "$SHIP_RC" "$SHIP_OUT"

# #3236: PASS+NOTES counts only actual items under a Notes header, falling back when absent or empty.
h6=$(r19_pr 9106 feat-r19-notes-section-4)
gh pr comment 9106 --repo example/repo --body "Verdict: PASS+NOTES head=$h6 verifier=ctx_verifier author=ctx_author agent=claude model=opus

Verified all unit tests and fixtures locally.
- Checked parser boundary cases
- Checked retry backoff limits
- Checked error messages
- Checked clean exit paths

Notes, none blocking:
1. First follow-up note
2. Second follow-up note
3. Third follow-up note
4. Fourth follow-up note" >/dev/null
run_ship --repo example/repo --pr 9106
expect_fail "R19b: summary + Notes, none blocking: + 4 numbered notes counts 4" "has 4 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"

gh pr comment 9106 --repo example/repo --body "- verified safe: note 1 checked in unit test
- verified safe: note 2 covered by fixture
- tracked in #3237" >/dev/null
run_ship --repo example/repo --pr 9106
expect_fail "R19b: 3 answers for 4 notes is still refused" "has 4 note(s), only 3 addressed" "$SHIP_RC" "$SHIP_OUT"

gh pr comment 9106 --repo example/repo --body "- verified safe: note 4 confirmed safe" >/dev/null
run_ship --repo example/repo --pr 9106
expect_pass "R19b: 4 answers for 4 notes under Notes, none blocking: merges" "shipped PR 9106" "$SHIP_RC" "$SHIP_OUT"

h7=$(r19_pr 9107 feat-r19-notes-not-blocking)
gh pr comment 9107 --repo example/repo --body "Verdict: PASS+NOTES head=$h7 verifier=ctx_verifier author=ctx_author agent=claude model=opus

Verified end to end.
- Summary bullet 1
- Summary bullet 2

Notes, not blocking:
1. First non-blocking item
2. Second non-blocking item" >/dev/null
run_ship --repo example/repo --pr 9107
expect_fail "R19b: Notes, not blocking: with summary above counts 2" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"
gh pr comment 9107 --repo example/repo --body "verified safe: item 1 checked
tracked in #3238" >/dev/null
run_ship --repo example/repo --pr 9107
expect_pass "R19b: Notes, not blocking: merges after 2 answers" "shipped PR 9107" "$SHIP_RC" "$SHIP_OUT"

h8=$(r19_pr 9108 feat-r19-notes-colon-and-wrap)
gh pr comment 9108 --repo example/repo --body "Verdict: PASS+NOTES head=$h8 verifier=ctx_verifier author=ctx_author agent=claude model=opus

Summary line above header.
- Summary bullet

Notes:
- First bullet note
- Second bullet note" >/dev/null
run_ship --repo example/repo --pr 9108
expect_fail "R19b: Notes: with 2 bullets counts 2" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"

h9=$(r19_pr 9109 feat-r19-heading-wrap-nested)
gh pr comment 9109 --repo example/repo --body "Verdict: PASS+NOTES head=$h9 verifier=ctx_verifier author=ctx_author agent=claude model=opus

Summary line above heading.

## Notes
- First note wrapped across
  a second line
  and a third line
  - nested sub-bullet belongs to item 1
- Second note with code fence:
  \`\`\`bash
  # bash comment is not a markdown heading
  echo ok
  \`\`\`

## Evidence
- Command output bullet not in notes" >/dev/null
run_ship --repo example/repo --pr 9109
expect_fail "R19b: ## Notes with 3-line wrap, nested bullet, code fence, and next heading counts 2" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"
gh pr comment 9109 --repo example/repo --body "verified safe: wrapped note checked
verified safe: code fence note checked" >/dev/null
run_ship --repo example/repo --pr 9109
expect_pass "R19b: ## Notes with 2 items merges after 2 answers" "shipped PR 9109" "$SHIP_RC" "$SHIP_OUT"

h10=$(r19_pr 9110 feat-r19-bold-and-nonblocking-heading)
gh pr comment 9110 --repo example/repo --body "Verdict: PASS+NOTES head=$h10 verifier=ctx_verifier author=ctx_author agent=claude model=opus

Summary line.

**Non-blocking notes:**
1. First item
2. Second item

Tag: same-family-different-model" >/dev/null
run_ship --repo example/repo --pr 9110
expect_fail "R19b: bold **Non-blocking notes:** counts 2 and ignores Tag metadata" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"

h11=$(r19_pr 9111 feat-r19-paragraph-and-bulletless)
gh pr comment 9111 --repo example/repo --body "Verdict: PASS+NOTES head=$h11 verifier=ctx_verifier author=ctx_author agent=claude model=opus

Summary line.

### Non-blocking notes
- First bullet
- Second bullet

Unbulleted paragraph after a blank line
still counts as one more note." >/dev/null
run_ship --repo example/repo --pr 9111
expect_fail "R19b: unbulleted paragraph after blank line inside notes section adds 1" "has 3 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"

h12=$(r19_pr 9112 feat-r19-bulletless-section)
gh pr comment 9112 --repo example/repo --body "Verdict: PASS+NOTES head=$h12 verifier=ctx_verifier author=ctx_author agent=claude model=opus

Summary line.

Notes:
First plain note line
Second plain note line" >/dev/null
run_ship --repo example/repo --pr 9112
expect_fail "R19b: bulletless Notes section counts each non-empty line" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"

h13=$(r19_pr 9113 feat-r19-empty-header-fallback)
gh pr comment 9113 --repo example/repo --body "Verdict: PASS+NOTES head=$h13 verifier=ctx_verifier author=ctx_author agent=claude model=opus

- Bullet above empty header 1
- Bullet above empty header 2

Notes:" >/dev/null
run_ship --repo example/repo --pr 9113
expect_fail "R19b: empty Notes header with bullets above falls back and refuses" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"

h14=$(r19_pr 9114 feat-r19-no-header-fallback)
gh pr comment 9114 --repo example/repo --body "Verdict: PASS+NOTES head=$h14 verifier=ctx_verifier author=ctx_author agent=claude model=opus

- First note without header
  continuation line counted by fallback" >/dev/null
run_ship --repo example/repo --pr 9114
expect_fail "R19b: no-header Verdict keeps fallback line count" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"
gh pr comment 9114 --repo example/repo --body "verified safe: first line answered" >/dev/null
run_ship --repo example/repo --pr 9114
expect_fail "R19b: no-header Verdict still refuses when only 1 of 2 lines is answered" "has 2 note(s), only 1 addressed" "$SHIP_RC" "$SHIP_OUT"
gh pr comment 9114 --repo example/repo --body "verified safe: second line answered" >/dev/null
run_ship --repo example/repo --pr 9114
expect_pass "R19b: no-header Verdict merges once every line is answered" "shipped PR 9114" "$SHIP_RC" "$SHIP_OUT"

# secops-finops PASS+NOTES follows the same Notes-header counting rules.
printf 'Secops: required\n' > "$so_dir/issue-9115.txt"
mf_pr_add 9115 feat-r19-secops-notes-header "Closes #9115" "script/r19-9115.sh"
h15=$(jq -r .headRefOid "$MF_GH_DIR/pr-9115.json")
mf_self_review 9115 "$h15"; set_checks 9115 "$green_checks"
post_verdict 9115 PASS "$h15"
gh pr comment 9115 --repo example/repo --body "Verdict: PASS+NOTES head=$h15 verifier=ctx_secops author=ctx_author agent=claude model=opus role=secops-finops

Reviewed auth and ledger invariants.
- Checked tenancy filter
- Checked idempotency key

Notes, none blocking:
1. Confirm key length limit
2. Confirm audit log retention" >/dev/null
run_ship --repo example/repo --pr 9115
expect_fail "R19b: secops PASS+NOTES with summary + Notes, none blocking: counts 2" "has 2 note(s), only 0 addressed" "$SHIP_RC" "$SHIP_OUT"
gh pr comment 9115 --repo example/repo --body "verified safe: key capped at 64 chars
tracked in #3239" >/dev/null
run_ship --repo example/repo --pr 9115
expect_pass "R19b: secops PASS+NOTES with Notes header merges after 2 answers" "shipped PR 9115" "$SHIP_RC" "$SHIP_OUT"

# ==============================================================================
# R22a: script/check-intent-roots.sh
# ==============================================================================
intent_repo="$work/intent-repo"
mkdir -p "$intent_repo/docs/intent/alpha"
"$MF_REAL_GIT" -C "$intent_repo" init -q -b main
printf '# spec\n' > "$intent_repo/docs/intent/alpha/spec.md"
"$MF_REAL_GIT" -C "$intent_repo" add docs/intent/alpha/spec.md
"$MF_REAL_GIT" -C "$intent_repo" commit -qm "add orphan spec"

out=$(bash "$here/check-intent-roots.sh" "$intent_repo" 2>&1); rc=$?
expect_fail "R22a: check-intent-roots fails when tracked spec.md lacks intent.md" "docs/intent/alpha/intent.md" "$rc" "$out"

# Untracked intent.md on disk must NOT satisfy the check.
printf '# untracked\n' > "$intent_repo/docs/intent/alpha/intent.md"
out=$(bash "$here/check-intent-roots.sh" "$intent_repo" 2>&1); rc=$?
expect_fail "R22a: check-intent-roots fails when sibling intent.md is untracked" "docs/intent/alpha/intent.md" "$rc" "$out"

# Symlink intent.md must NOT satisfy the check.
rm -f "$intent_repo/docs/intent/alpha/intent.md"
printf '# real\n' > "$intent_repo/other.md"
ln -s ../../other.md "$intent_repo/docs/intent/alpha/intent.md"
"$MF_REAL_GIT" -C "$intent_repo" add other.md docs/intent/alpha/intent.md
"$MF_REAL_GIT" -C "$intent_repo" commit -qm "add symlink intent"
out=$(bash "$here/check-intent-roots.sh" "$intent_repo" 2>&1); rc=$?
expect_fail "R22a: check-intent-roots fails when sibling intent.md is a symlink" "docs/intent/alpha/intent.md" "$rc" "$out"

# Real regular tracked intent.md passes; tickets.md without intent.md fails.
rm -f "$intent_repo/docs/intent/alpha/intent.md"
printf '# alpha intent\n' > "$intent_repo/docs/intent/alpha/intent.md"
"$MF_REAL_GIT" -C "$intent_repo" add docs/intent/alpha/intent.md
"$MF_REAL_GIT" -C "$intent_repo" commit -qm "real intent"
out=$(bash "$here/check-intent-roots.sh" "$intent_repo" 2>&1); rc=$?
expect_pass "R22a: check-intent-roots passes when regular tracked intent.md exists" "" "$rc" "$out"

mkdir -p "$intent_repo/docs/intent/beta"
printf '# tickets\n' > "$intent_repo/docs/intent/beta/tickets.md"
"$MF_REAL_GIT" -C "$intent_repo" add docs/intent/beta/tickets.md
"$MF_REAL_GIT" -C "$intent_repo" commit -qm "orphan tickets"
out=$(bash "$here/check-intent-roots.sh" "$intent_repo" 2>&1); rc=$?
expect_fail "R22a: check-intent-roots fails when tracked tickets.md lacks intent.md" "docs/intent/beta/intent.md" "$rc" "$out"

# Spec parity rule (#3336): folders dated 2026-12-31 or later with Accepted intent.md require
# spec.md to carry Status: ... Accepted ... or Status: Proposed <date> (open: <question>).
parity_repo="$work/intent-parity-repo"
mkdir -p "$parity_repo/docs/intent/2026-12-30-old"
"$MF_REAL_GIT" -C "$parity_repo" init -q -b main
printf '# Old intent\n\nStatus: Proposed 2026-12-29 · Accepted 2026-12-30\n' > "$parity_repo/docs/intent/2026-12-30-old/intent.md"
printf '# Old spec\n\nStatus: Proposed 2026-12-30\n' > "$parity_repo/docs/intent/2026-12-30-old/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" add docs/intent/2026-12-30-old
"$MF_REAL_GIT" -C "$parity_repo" commit -qm "older accepted intent with bare proposed spec"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_pass "R22a: check-intent-roots exits 0 for 2026-12-30 folder with Accepted intent and bare Proposed spec" "" "$rc" "$out"

mkdir -p "$parity_repo/docs/intent/2026-12-31-proposed-intent"
printf '# Unaccepted intent\n\nStatus: Proposed 2026-12-31\n' > "$parity_repo/docs/intent/2026-12-31-proposed-intent/intent.md"
printf '# Draft spec\n\nStatus: Proposed 2026-12-31\n' > "$parity_repo/docs/intent/2026-12-31-proposed-intent/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" add docs/intent/2026-12-31-proposed-intent
"$MF_REAL_GIT" -C "$parity_repo" commit -qm "proposed intent with bare proposed spec"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_pass "R22a: check-intent-roots exits 0 for 2026-12-31 folder when intent is not Accepted" "" "$rc" "$out"

mkdir -p "$parity_repo/docs/intent/2026-12-31-new"
printf '# New intent\n\nStatus: Proposed 2026-12-30 · Accepted 2026-12-31\n' > "$parity_repo/docs/intent/2026-12-31-new/intent.md"
printf '# New spec\n\nStatus: Proposed 2026-12-31\n' > "$parity_repo/docs/intent/2026-12-31-new/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" add docs/intent/2026-12-31-new
"$MF_REAL_GIT" -C "$parity_repo" commit -qm "2026-12-31 accepted intent with bare proposed spec"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_fail "R22a: check-intent-roots exits 1 for 2026-12-31 folder with Accepted intent and bare Proposed spec" "docs/intent/2026-12-31-new/spec.md" "$rc" "$out"

printf '# New spec\n\nStatus: Proposed 2026-12-31 (open: )\n' > "$parity_repo/docs/intent/2026-12-31-new/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" commit -qam "empty open question"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_fail "R22a: check-intent-roots rejects empty open question on 2026-12-31 spec" "docs/intent/2026-12-31-new/spec.md" "$rc" "$out"

printf '# New spec\n\nStatus: Proposed 2026-12-31 (open: which billing tier applies?)\n' > "$parity_repo/docs/intent/2026-12-31-new/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" commit -qam "proposed spec with open question"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_pass "R22a: check-intent-roots passes Proposed spec with an open: question" "" "$rc" "$out"

printf '# New spec\n\nStatus: Proposed 2026-12-31 · Accepted 2026-12-31 (inherits intent)\n' > "$parity_repo/docs/intent/2026-12-31-new/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" commit -qam "accepted spec inheriting intent"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_pass "R22a: check-intent-roots passes Accepted spec under Accepted intent" "" "$rc" "$out"

mkdir -p "$parity_repo/docs/intent/2027-01-02-future"
printf '# Future intent\n\nStatus: Accepted 2027-01-02\n' > "$parity_repo/docs/intent/2027-01-02-future/intent.md"
printf '# Future spec\n\nStatus: Proposed\n' > "$parity_repo/docs/intent/2027-01-02-future/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" add docs/intent/2027-01-02-future
"$MF_REAL_GIT" -C "$parity_repo" commit -qm "future folder bare proposed spec"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_fail "R22a: check-intent-roots exits 1 for 2027-01-02 folder with bare Proposed spec" "docs/intent/2027-01-02-future/spec.md" "$rc" "$out"

printf '# Future spec\n\nStatus: Accepted 2027-01-02\n' > "$parity_repo/docs/intent/2027-01-02-future/spec.md"
"$MF_REAL_GIT" -C "$parity_repo" commit -qam "future folder accepted spec"
out=$(bash "$here/check-intent-roots.sh" "$parity_repo" 2>&1); rc=$?
expect_pass "R22a: check-intent-roots exits 0 for 2027-01-02 folder once spec is Accepted" "" "$rc" "$out"

# ==============================================================================
# R22b: script/check-ux-scar.sh
# ==============================================================================
ux_repo="$work/ux-repo"
mkdir -p "$ux_repo/web/src/components" "$ux_repo/web/src/utils" "$ux_repo/web/e2e/regression/ux-invariants" "$ux_repo/ios/Views" "$ux_repo/ios/UITests"
"$MF_REAL_GIT" -C "$ux_repo" init -q -b main
printf 'export const Modal = () => null;\n' > "$ux_repo/web/src/components/Modal.tsx"
printf 'export const fmt = (x: string) => x;\n' > "$ux_repo/web/src/utils/fmt.ts"
printf 'struct CheckoutView {}\n' > "$ux_repo/ios/Views/CheckoutView.swift"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "base"
ux_base=$("$MF_REAL_GIT" -C "$ux_repo" rev-parse HEAD)

# UI bugfix with no regression test fails.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-no-test "$ux_base"
printf 'export const Modal = () => <div />;\n' > "$ux_repo/web/src/components/Modal.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): modal overlap on mobile"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar fails UI bugfix with no regression test" "scar" "$rc" "$out"

# UI bugfix with ONLY a helper unit test fails.
printf 'test("fmt", () => {});\n' > "$ux_repo/web/src/utils/fmt.test.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): add helper unit test only"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar fails UI bugfix with helper unit test only" "scar" "$rc" "$out"

# UI bugfix with unnumbered ux-invariants filename fails.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-unnumbered "$ux_base"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
printf 'export const Modal = () => <div />;\n' > "$ux_repo/web/src/components/Modal.tsx"
printf 'test("modal", () => {});\n' > "$ux_repo/web/e2e/regression/ux-invariants/modal-overlap.spec.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): modal overlap"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar rejects unnumbered ux-invariants filename" "ux-<issue>-<slug>" "$rc" "$out"

# UI bugfix with zero-padded sequential filename fails.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-seq "$ux_base"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
printf 'export const Modal = () => <div />;\n' > "$ux_repo/web/src/components/Modal.tsx"
printf 'test("modal", () => {});\n' > "$ux_repo/web/e2e/regression/ux-invariants/01-modal.spec.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): modal overlap"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar rejects sequential 01-modal.spec.ts filename" "ux-<issue>-<slug>" "$rc" "$out"

"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-ux-01 "$ux_base"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
printf 'export const Modal = () => <div />;\n' > "$ux_repo/web/src/components/Modal.tsx"
printf 'test("modal", () => {});\n' > "$ux_repo/web/e2e/regression/ux-invariants/ux-01-modal.spec.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): modal overlap"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar rejects zero-padded ux-01-modal.spec.ts filename" "ux-<issue>-<slug>" "$rc" "$out"

# Valid issue-numbered ux-invariants scar test passes.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-good "$ux_base"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
printf 'export const Modal = () => <div />;\n' > "$ux_repo/web/src/components/Modal.tsx"
printf 'test("modal", () => {});\n' > "$ux_repo/web/e2e/regression/ux-invariants/ux-3183-modal-overlap.spec.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): modal overlap"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_pass "R22b: check-ux-scar passes UI bugfix with ux-<issue>-<slug>.spec.ts" "" "$rc" "$out"

# Native iOS UI bugfix with UITests passes.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-ios-good "$ux_base"
mkdir -p "$ux_repo/ios/UITests"
printf 'struct CheckoutView { let ok = true }\n' > "$ux_repo/ios/Views/CheckoutView.swift"
printf 'final class CheckoutUx3183UITests {}\n' > "$ux_repo/ios/UITests/CheckoutUx3183UITests.swift"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ios): checkout button clipping"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_pass "R22b: check-ux-scar passes iOS UI bugfix with UITests" "" "$rc" "$out"

# Non-UI bugfix passes without scar test.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-non-ui "$ux_base"
printf 'export const fmt = (x: string) => x.trim();\n' > "$ux_repo/web/src/utils/fmt.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix: trim string"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_pass "R22b: check-ux-scar passes non-UI bugfix" "" "$rc" "$out"

# Non-UI Swift bugfix (AuthClient.swift + ReviewService.swift) passes with "no UI code changed".
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-swift-service "$ux_base"
mkdir -p "$ux_repo/ios/Services" "$ux_repo/ios/Tests"
printf 'final class AuthClient {}\n' > "$ux_repo/ios/Services/AuthClient.swift"
printf 'final class AuthClientTests {}\n' > "$ux_repo/ios/Tests/AuthClientTests.swift"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ios): retry token refresh"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_pass "R22b: check-ux-scar ignores non-UI Swift service file" "no UI code changed" "$rc" "$out"

"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-swift-review-service "$ux_base"
mkdir -p "$ux_repo/ios/Services"
printf 'final class ReviewService {}\n' > "$ux_repo/ios/Services/ReviewService.swift"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ios): handle empty review payload"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_pass "R22b: check-ux-scar ignores ReviewService.swift (case-sensitive View match)" "no UI code changed" "$rc" "$out"

# Negative guard: iOS UI file LoginView.swift with no scar test still fails.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-ios-no-test "$ux_base"
mkdir -p "$ux_repo/ios/Views"
printf 'struct LoginView {}\n' > "$ux_repo/ios/Views/LoginView.swift"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ios): align login button"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar fails iOS LoginView.swift bugfix without scar test" "UX-scar: exempt" "$rc" "$out"

# PR title decides bugfix: feat(ui) title overrides fix: follow-up commit subject.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B feat-card-with-fix-commit "$ux_base"
printf 'export const Card = () => null;\n' > "$ux_repo/web/src/components/Card.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "feat(ui): add card"
printf 'export const Card = () => <div />;\n' > "$ux_repo/web/src/components/Card.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix: address review"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD --title 'feat(ui): card' 2>&1); rc=$?
expect_pass "R22b: check-ux-scar uses feat(ui) title over fix: commit subject" "not a UI/UX bugfix" "$rc" "$out"

# PR title decides bugfix: fix(ui) title catches neutral commit subjects.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-modal-neutral-commits "$ux_base"
printf 'export const Modal = () => <span />;\n' > "$ux_repo/web/src/components/Modal.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "wip"
printf 'export const Modal = () => <div />;\n' > "$ux_repo/web/src/components/Modal.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "modal overlap"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD --title 'fix(ui): modal overlap' 2>&1); rc=$?
expect_fail "R22b: check-ux-scar uses fix(ui) title on neutral commits and names exemption" "UX-scar: exempt" "$rc" "$out"

# Deleting an existing scar test must NOT count as proof.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B base-with-scar "$ux_base"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
printf 'test("modal", () => {});\n' > "$ux_repo/web/e2e/regression/ux-invariants/ux-12-modal.spec.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "test: existing modal scar test"
ux_scar_base=$("$MF_REAL_GIT" -C "$ux_repo" rev-parse HEAD)

"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-delete-scar "$ux_scar_base"
printf 'export const Modal = () => <section />;\n' > "$ux_repo/web/src/components/Modal.tsx"
"$MF_REAL_GIT" -C "$ux_repo" rm -q web/e2e/regression/ux-invariants/ux-12-modal.spec.ts
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): modal cleanup"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_scar_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar refuses deleted scar test as proof" "UX-scar: exempt" "$rc" "$out"

# Paired guard: same diff adding ux-12-modal.spec.ts passes, without it fails.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-add-ux-12 "$ux_base"
printf 'export const Modal = () => <article />;\n' > "$ux_repo/web/src/components/Modal.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui): modal sizing"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar fails Modal.tsx fix without ux-12-modal.spec.ts" "UX-scar: exempt" "$rc" "$out"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
printf 'test("modal", () => {});\n' > "$ux_repo/web/e2e/regression/ux-invariants/ux-12-modal.spec.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "test(ux): add ux-12-modal.spec.ts"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_pass "R22b: check-ux-scar passes Modal.tsx fix with added ux-12-modal.spec.ts" "" "$rc" "$out"

# #3635: Conventional-commit breaking-change '!' titles and subjects count as bugfixes; feat(ui)!: does not.
"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-breaking-title "$ux_base"
printf 'export const Modal = () => <header />;\n' > "$ux_repo/web/src/components/Modal.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "modal update"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD --title 'fix(ui)!: x' 2>&1); rc=$?
expect_fail "R22b: check-ux-scar refuses fix(ui)!: x UI diff with no regression test" "UX-scar: exempt" "$rc" "$out"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD --title 'fix!: x' 2>&1); rc=$?
expect_fail "R22b: check-ux-scar refuses fix!: x UI diff with no regression test" "UX-scar: exempt" "$rc" "$out"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD --title 'hotfix(ui)!: x' 2>&1); rc=$?
expect_fail "R22b: check-ux-scar refuses hotfix(ui)!: x UI diff with no regression test" "UX-scar: exempt" "$rc" "$out"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD --title 'feat(ui)!: x' 2>&1); rc=$?
expect_pass "R22b: check-ux-scar does not treat feat(ui)!: x as a bugfix" "not a UI/UX bugfix" "$rc" "$out"

"$MF_REAL_GIT" -C "$ux_repo" checkout -q -B fix-breaking-commit "$ux_base"
printf 'export const Modal = () => <footer />;\n' > "$ux_repo/web/src/components/Modal.tsx"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "fix(ui)!: x"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD 2>&1); rc=$?
expect_fail "R22b: check-ux-scar refuses fix(ui)!: commit subject with no regression test" "UX-scar: exempt" "$rc" "$out"
mkdir -p "$ux_repo/web/e2e/regression/ux-invariants"
printf 'test("modal", () => {});\n' > "$ux_repo/web/e2e/regression/ux-invariants/ux-3635-modal-breaking.spec.ts"
"$MF_REAL_GIT" -C "$ux_repo" add .
"$MF_REAL_GIT" -C "$ux_repo" commit -qm "test(ux): add ux-3635-modal-breaking.spec.ts"
out=$(bash "$here/check-ux-scar.sh" --repo "$ux_repo" --base "$ux_base" --head HEAD --title 'fix(ui)!: x' 2>&1); rc=$?
expect_pass "R22b: check-ux-scar passes fix(ui)!: x once regression test is added" "ux-3635-modal-breaking.spec.ts" "$rc" "$out"

# ==============================================================================
# R22c: head-checks.sh wiring of check-intent-roots.sh and check-ux-scar.sh
# ==============================================================================
hc_repo="$work/hc-repo"
hc_home="$work/hc-home"
mkdir -p "$hc_repo/.agents" "$hc_repo/web/src/components" "$hc_home"
"$MF_REAL_GIT" -C "$hc_repo" init -q -b main
printf 'true\n' > "$hc_repo/.agents/head-checks.conf"
printf 'export const Card = () => null;\n' > "$hc_repo/web/src/components/Card.tsx"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "init"
hc_base=$("$MF_REAL_GIT" -C "$hc_repo" rev-parse HEAD)
"$MF_REAL_GIT" -C "$hc_repo" update-ref refs/remotes/origin/main "$hc_base"

# head-checks fails on missing intent.md
"$MF_REAL_GIT" -C "$hc_repo" checkout -q -B hc-bad-intent "$hc_base"
mkdir -p "$hc_repo/docs/intent/orphan"
printf '# spec\n' > "$hc_repo/docs/intent/orphan/spec.md"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "docs: add orphan spec"
out=$(HOME="$hc_home" HEAD_CHECKS_WAIT_SECONDS=0 bash "$here/head-checks.sh" --repo "$hc_repo" --ref HEAD --base "$hc_base" 2>&1); rc=$?
expect_fail "R22c: head-checks fails closed when check-intent-roots fails" "check-intent-roots" "$rc" "$out"

# head-checks passes once tracked intent.md is added
printf '# intent\n' > "$hc_repo/docs/intent/orphan/intent.md"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "docs: add sibling intent"
out=$(HOME="$hc_home" HEAD_CHECKS_WAIT_SECONDS=0 bash "$here/head-checks.sh" --repo "$hc_repo" --ref HEAD --base "$hc_base" 2>&1); rc=$?
expect_pass "R22c: head-checks passes when intent.md is tracked" "Checks: PASS" "$rc" "$out"

# head-checks fails on UI bugfix without scar test
"$MF_REAL_GIT" -C "$hc_repo" checkout -q -B hc-bad-ux "$hc_base"
printf 'export const Card = () => <div />;\n' > "$hc_repo/web/src/components/Card.tsx"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "fix(ui): card overflow"
out=$(HOME="$hc_home" HEAD_CHECKS_WAIT_SECONDS=0 bash "$here/head-checks.sh" --repo "$hc_repo" --ref HEAD --base "$hc_base" 2>&1); rc=$?
expect_fail "R22c: head-checks fails closed when check-ux-scar fails" "check-ux-scar" "$rc" "$out"

# head-checks passes once issue-numbered scar test is added
mkdir -p "$hc_repo/web/e2e/regression/ux-invariants"
printf 'test("card", () => {});\n' > "$hc_repo/web/e2e/regression/ux-invariants/ux-3183-card-overflow.spec.ts"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "test(ux): add scar test"
out=$(HOME="$hc_home" HEAD_CHECKS_WAIT_SECONDS=0 bash "$here/head-checks.sh" --repo "$hc_repo" --ref HEAD --base "$hc_base" 2>&1); rc=$?
expect_pass "R22c: head-checks passes UI bugfix once ux-<issue>-<slug>.spec.ts is added" "Checks: PASS" "$rc" "$out"

# head-checks --pr passes the PR title to check-ux-scar.sh
hc_pr_gh="$work/hc-pr-gh-bin"
mkdir -p "$hc_pr_gh"
"$MF_REAL_GIT" -C "$hc_repo" checkout -q -B hc-pr-feat-title "$hc_base"
printf 'export const Card = () => <p />;\n' > "$hc_repo/web/src/components/Card.tsx"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "feat(ui): update card"
printf 'export const Card = () => <main />;\n' > "$hc_repo/web/src/components/Card.tsx"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "fix: address review"
hc_pr_head=$("$MF_REAL_GIT" -C "$hc_repo" rev-parse HEAD)
cat > "$hc_pr_gh/gh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = pr ] && [ "\${2:-}" = view ]; then
  printf '{"headRefOid":"%s","baseRefOid":"%s","headRefName":"%s","title":"%s"}\n' \
    "\$HC_TEST_HEAD" "$hc_base" "\$HC_TEST_BRANCH" "\$HC_TEST_TITLE"
  exit 0
fi
if [ "\${1:-}" = pr ] && [ "\${2:-}" = comment ]; then
  exit 0
fi
exit 1
EOF
chmod +x "$hc_pr_gh/gh"
out=$(PATH="$hc_pr_gh:$PATH" HOME="$hc_home" HEAD_CHECKS_WAIT_SECONDS=0 HEAD_CHECKS_TRIGGER_REVIEW=0 \
  HC_TEST_HEAD="$hc_pr_head" HC_TEST_BRANCH="hc-pr-feat-title" HC_TEST_TITLE="feat(ui): card" \
  bash "$here/head-checks.sh" --repo "$hc_repo" --pr 42 2>&1); rc=$?
expect_pass "R22c: head-checks --pr passes feat(ui) title so fix: commit does not fail" "--title" "$rc" "$out"

# head-checks --pr with fix(ui) title catches neutral commits and logs --title
"$MF_REAL_GIT" -C "$hc_repo" checkout -q -B hc-pr-fix-title "$hc_base"
printf 'export const Card = () => <aside />;\n' > "$hc_repo/web/src/components/Card.tsx"
"$MF_REAL_GIT" -C "$hc_repo" add .
"$MF_REAL_GIT" -C "$hc_repo" commit -qm "wip"
hc_pr_fix_head=$("$MF_REAL_GIT" -C "$hc_repo" rev-parse HEAD)
out=$(PATH="$hc_pr_gh:$PATH" HOME="$hc_home" HEAD_CHECKS_WAIT_SECONDS=0 HEAD_CHECKS_TRIGGER_REVIEW=0 \
  HC_TEST_HEAD="$hc_pr_fix_head" HC_TEST_BRANCH="hc-pr-fix-title" HC_TEST_TITLE="fix(ui): card overflow" \
  bash "$here/head-checks.sh" --repo "$hc_repo" --pr 42 2>&1); rc=$?
expect_fail "R22c: head-checks --pr passes fix(ui) title on neutral commit and fails closed" "--title" "$rc" "$out"

# ==============================================================================
# R23: script/check-muggle-report.py and muggle-walk-close.sh wiring
# ==============================================================================
muggle_home="$work/muggle-home"
muggle_walks="$muggle_home/.cache/agent-team/walks"
mkdir -p "$muggle_walks/slot-1/.claude" "$muggle_walks/archive"

good_report() {
  cat <<'EOF'
# Walk Report

## Findings

### Finding 1: Save button unclear
1. **Screen:** Store Settings
2. **Exact taps:**
   1. Tap Settings
   2. Tap Save
3. **Before/after PNG:** 01-settings-before.png, 02-settings-after.png
4. **Exact words:** "Unable to process"
5. **sha:** 0123456789abcdef0123456789abcdef01234567
6. **Device:** iPhone 16 Pro, iOS 18.2, 390x844
7. **Persona:** Taiwan shop owner, 50, iPhone

Expected clear message; severity: annoyed.
EOF
}

# Valid walk passes check-muggle-report.py
w_good="$work/walk-good"
mkdir -p "$w_good/screenshots"
: > "$w_good/screenshots/01-settings-before.png"
: > "$w_good/screenshots/02-settings-after.png"
good_report > "$w_good/report.md"
out=$(python3 "$here/check-muggle-report.py" "$w_good" 2>&1); rc=$?
expect_pass "R23: check-muggle-report passes valid screenshots and 7-field Finding" "" "$rc" "$out"

# Bad filename shape (<seq>-<screen>.png missing unit) fails
w_shape="$work/walk-bad-shape"
mkdir -p "$w_shape/screenshots"
: > "$w_shape/screenshots/01-home.png"
good_report > "$w_shape/report.md"
out=$(python3 "$here/check-muggle-report.py" "$w_shape" 2>&1); rc=$?
expect_fail "R23: check-muggle-report rejects 2-segment screenshot filename" "01-home.png" "$rc" "$out"

# Verdict words in screenshot filenames fail closed
for vw in pass fail bug broken hold; do
  w_vw="$work/walk-vw-$vw"
  mkdir -p "$w_vw/screenshots"
  : > "$w_vw/screenshots/01-settings-${vw}.png"
  good_report > "$w_vw/report.md"
  out=$(python3 "$here/check-muggle-report.py" "$w_vw" 2>&1); rc=$?
  expect_fail "R23: check-muggle-report rejects verdict word '$vw' in filename" "$vw" "$rc" "$out"
done

# Finding missing a required field (Persona) fails
w_missing_field="$work/walk-missing-field"
mkdir -p "$w_missing_field/screenshots"
: > "$w_missing_field/screenshots/01-settings-home.png"
good_report | grep -v 'Persona:' > "$w_missing_field/report.md"
out=$(python3 "$here/check-muggle-report.py" "$w_missing_field" 2>&1); rc=$?
expect_fail "R23: check-muggle-report fails when Finding omits Persona" "Persona" "$rc" "$out"

# Finding with empty field value (sha:) fails
w_empty_field="$work/walk-empty-field"
mkdir -p "$w_empty_field/screenshots"
: > "$w_empty_field/screenshots/01-settings-home.png"
good_report | sed 's/5\. \*\*sha:\*\* .*/5. **sha:**/' > "$w_empty_field/report.md"
out=$(python3 "$here/check-muggle-report.py" "$w_empty_field" 2>&1); rc=$?
expect_fail "R23: check-muggle-report fails when Finding has empty sha field" "sha" "$rc" "$out"

# Zero-findings report passes
w_zero="$work/walk-zero"
mkdir -p "$w_zero/screenshots"
: > "$w_zero/screenshots/01-settings-home.png"
printf '# Walk Report\n\n## Findings\nNo findings.\n' > "$w_zero/report.md"
out=$(python3 "$here/check-muggle-report.py" "$w_zero" 2>&1); rc=$?
expect_pass "R23: check-muggle-report passes zero-findings report" "" "$rc" "$out"

# F1. heading missing Persona fails closed
f1_missing="$work/walk-f1-missing"
mkdir -p "$f1_missing/screenshots"
: > "$f1_missing/screenshots/01-u1-shop.png"
: > "$f1_missing/screenshots/02-u1-line.png"
printf '%s\n' \
  '## Findings' \
  '' \
  '#### F1. Login wall' \
  '- **Screen**: LINE' \
  '- **Exact taps**: 1 open the link' \
  '- **Before/after PNG**: 01-u1-shop.png / 02-u1-line.png' \
  '- **Exact words**: Log in' \
  '- **sha**: 0123456' \
  '- **Device**: Chrome 390x844' > "$f1_missing/report.md"
out=$(python3 "$here/check-muggle-report.py" "$f1_missing" 2>&1); rc=$?
expect_fail "R23: check-muggle-report rejects #### F1. finding missing Persona" "Persona" "$rc" "$out"

# F1. heading with Device / Viewport and Before and after PNG label variants passes
f1_variants="$work/walk-f1-variants"
mkdir -p "$f1_variants/screenshots"
: > "$f1_variants/screenshots/01-u1-shop.png"
: > "$f1_variants/screenshots/02-u1-line.png"
printf '%s\n' \
  '## Findings' \
  '' \
  '#### F1. Login wall' \
  '- **Screen**: LINE' \
  '- **Exact taps**: 1 open the link' \
  '- **Before and after PNG**: 01-u1-shop.png / 02-u1-line.png' \
  '- **Exact words**: Log in' \
  '- **sha**: 0123456' \
  '- **Device / Viewport**: Chrome 390x844' \
  '- **Persona**: Taiwan shop owner, 50, iPhone' > "$f1_variants/report.md"
out=$(python3 "$here/check-muggle-report.py" "$f1_variants" 2>&1); rc=$?
expect_pass "R23: check-muggle-report accepts #### F1. with Device / Viewport and Before and after PNG" "" "$rc" "$out"

# F2. heading with label variants still fails closed when Exact taps is missing
f2_missing="$work/walk-f2-missing"
mkdir -p "$f2_missing/screenshots"
: > "$f2_missing/screenshots/01-u1-shop.png"
printf '%s\n' \
  '## Findings' \
  '' \
  '### F2. Save confusion' \
  '- **Screen**: Settings' \
  '- **Before and after PNG**: 01-u1-shop.png / 02-u1-shop.png' \
  '- **Exact words**: Error' \
  '- **sha**: 0123456' \
  '- **Device / Viewport**: Chrome 390x844' \
  '- **Persona**: Taiwan shop owner, 50, iPhone' > "$f2_missing/report.md"
out=$(python3 "$here/check-muggle-report.py" "$f2_missing" 2>&1); rc=$?
expect_fail "R23: check-muggle-report rejects ### F2. with label variants when Exact taps is missing" "Exact taps" "$rc" "$out"

# R23 redesign contract: field-label detection, findings sections, summary bullets, piped lines.
r23_run() {
  local name=$1 body=$2
  local d="$work/walk-r23-$name"
  mkdir -p "$d/screenshots"
  : > "$d/screenshots/01-u1-shop.png"
  : > "$d/screenshots/02-u1-line.png"
  printf '%s\n' "$body" > "$d/report.md"
  python3 "$here/check-muggle-report.py" "$d" 2>&1
}

# Red-first row 1: ## Findings, ### 1. Login wall, no Persona -> exit 1
out=$(r23_run num-no-persona $'## Findings\n\n### 1. Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Log in\n- sha: 0123456\n- Device: Chrome 390x844'); rc=$?
expect_fail "R23: ## Findings ### 1. Login wall missing Persona fails" "Persona" "$rc" "$out"

# Red-first row 2: ## Findings, ### Login wall, no Persona -> exit 1
out=$(r23_run plain-no-persona $'## Findings\n\n### Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Log in\n- sha: 0123456\n- Device: Chrome 390x844'); rc=$?
expect_fail "R23: ## Findings ### Login wall missing Persona fails" "Persona" "$rc" "$out"

# Red-first row 3: ## Defects, ### 1. heading, no Persona -> exit 1
out=$(r23_run defects-num-no-persona $'## Defects\n\n### 1. Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Log in\n- sha: 0123456\n- Device: Chrome 390x844'); rc=$?
expect_fail "R23: ## Defects ### 1. heading missing Persona fails" "Persona" "$rc" "$out"

# Red-first row 4: ### 1. heading in a findings section, no fields -> exit 1
out=$(r23_run num-no-fields $'## Findings\n\n### 1. Stuck\n\n#### F1. Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Log in\n- sha: 0123456\n- Device: Chrome 390x844\n- Persona: Owner'); rc=$?
expect_fail "R23: ### 1. heading in findings section with no fields fails" "### 1. Stuck" "$rc" "$out"

# Red-first row 5: Fields under ## Friction, plain title, no Persona -> exit 1
out=$(r23_run friction-plain-no-persona $'## Friction\n\n### Confusing CTA\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Go\n- sha: 0123456\n- Device: Chrome 390x844'); rc=$?
expect_fail "R23: fields under ## Friction plain title missing Persona fails" "### Confusing CTA" "$rc" "$out"

# Red-first row 6: Two bullet findings, no findings section, first lacks Persona -> exit 1
out=$(r23_run two-bullets-first-no-persona $'- **Screen**: LINE\n- **Exact taps**: 1\n- **Before/after PNG**: 01-u1-shop.png\n- **Exact words**: Log in\n- **sha**: 0123456\n- **Device**: Chrome 390x844\n\n- **Screen**: Settings\n- **Exact taps**: 2\n- **Before/after PNG**: 02-u1-line.png\n- **Exact words**: Save\n- **sha**: 0123456\n- **Device**: Chrome 390x844\n- **Persona**: Owner'); rc=$?
expect_fail "R23: two bullet findings with no findings section, first lacks Persona fails" "Persona" "$rc" "$out"

# Red-first row 7: Findings section with prose only, no issues said elsewhere -> exit 1
out=$(r23_run empty-findings-prose $'## Summary\nOverall there are no issues in checkout.\n\n## Findings\nWe walked five screens and took notes.'); rc=$?
expect_fail "R23: findings section with prose only fails even if no issues is elsewhere" "Findings" "$rc" "$out"

# Red-first row 8: Summary bullet - F1: Login wall (stuck), then a full ### F1. -> exit 0
out=$(r23_run summary-bullet-then-f1 $'- F1: Login wall (stuck)\n\n### F1. Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Log in\n- sha: 0123456\n- Device: Chrome 390x844\n- Persona: Owner'); rc=$?
expect_pass "R23: summary bullet - F1 followed by full ### F1. passes" "ok (1 findings checked)" "$rc" "$out"

# Red-first row 9: Full finding using Exact words on screen -> exit 0
out=$(r23_run exact-words-on-screen $'## Findings\n\n### F1. Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words on screen: Log in\n- sha: 0123456\n- Device: Chrome 390x844\n- Persona: Owner'); rc=$?
expect_pass "R23: full finding using Exact words on screen passes" "ok (1 findings checked)" "$rc" "$out"

# Guard row 10: ### 1. and plain title findings, all seven fields -> exit 0
out=$(r23_run num-and-plain-full $'## Findings\n\n### 1. First\n- Screen: A\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: x\n- sha: 0123456\n- Device: Chrome\n- Persona: Owner\n\n### Plain title\n- Screen: B\n- Exact taps: 2\n- Before/after PNG: 02-u1-line.png\n- Exact words: y\n- sha: 0123456\n- Device: Chrome\n- Persona: Owner'); rc=$?
expect_pass "R23: ### 1. and plain title findings with all seven fields pass" "ok (2 findings checked)" "$rc" "$out"

# Guard row 11: Two full bullet findings with the piped sha line -> exit 0
out=$(r23_run two-bullets-piped $'- **Screen**: A\n- **Exact taps**: 1\n- **Before/after PNG**: 01-u1-shop.png\n- **Exact words**: x\n- **sha**: 0123456 | **Device**: Chrome 390x844 | **Persona**: Owner\n\n- **Screen**: B\n- **Exact taps**: 2\n- **Before/after PNG**: 02-u1-line.png\n- **Exact words**: y\n- **sha**: 0123456 | **Device / Viewport**: Chrome 390x844 | **Persona**: Owner'); rc=$?
expect_pass "R23: two full bullet findings with piped sha line pass" "ok (2 findings checked)" "$rc" "$out"

# Guard row 12: Screen value that contains " | " -> exit 0
out=$(r23_run screen-with-pipe $'### F1. Sign in\n- Screen: Sign in | example.com\n- Exact taps: 1\n- Before / After PNG: 01-u1-shop.png\n- Exact words: Sign in\n- sha: 0123456 | Device: Chrome | Persona: Owner'); rc=$?
expect_pass "R23: Screen value containing ' | ' stays whole and passes" "ok (1 findings checked)" "$rc" "$out"

# Guard row 13: ### 1. heading outside a findings section, then No findings. -> exit 0
out=$(r23_run num-outside-section $'## Walkthrough\n\n### 1. First step\nOpened home screen.\n\n## Findings\nNo findings.'); rc=$?
expect_pass "R23: ### 1. heading outside findings section then No findings passes" "ok (0 findings checked)" "$rc" "$out"

# Guard row 14: sha, Device and Persona header, then No findings. -> exit 0
out=$(r23_run header-then-none $'# Walk Report\nsha: 0123456 | Device: Chrome 390x844 | Persona: Owner\n\n## Findings\nNo findings.'); rc=$?
expect_pass "R23: sha Device Persona header then No findings passes" "ok (0 findings checked)" "$rc" "$out"

# Guard row 15: Full finding, then ### What worked well -> exit 0
out=$(r23_run finding-then-worked $'## Findings\n\n### F1. Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Log in\n- sha: 0123456\n- Device: Chrome\n- Persona: Owner\n\n### What worked well\nNavigation was fast.'); rc=$?
expect_pass "R23: full finding followed by ### What worked well passes" "ok (1 findings checked)" "$rc" "$out"

# Guard row 16: ### A. Stuck above a full #### F1. -> exit 0
out=$(r23_run letter-group-then-f1 $'## Findings\n\n### A. Stuck\n\n#### F1. Login wall\n- Screen: LINE\n- Exact taps: 1\n- Before/after PNG: 01-u1-shop.png\n- Exact words: Log in\n- sha: 0123456\n- Device: Chrome\n- Persona: Owner'); rc=$?
expect_pass "R23: ### A. Stuck group heading above full #### F1. passes" "ok (1 findings checked)" "$rc" "$out"

# Extra boundary: stray Screen: outside findings section passes; non-contract labels fail.
out=$(r23_run stray-screen $'# Notes\nScreen: Home\nChecked layout.'); rc=$?
expect_pass "R23: stray Screen line outside findings section is not a finding" "ok (0 findings checked)" "$rc" "$out"

out=$(r23_run non-contract-labels $'## Findings\n\n### F1. Bad labels\n- Screen: Home\n- Taps: 1\n- Before / after: 01-u1-shop.png\n- Words: Hi\n- sha: 0123456\n- Device: Chrome\n- Persona: Owner'); rc=$?
expect_fail "R23: non-contract labels Taps, Words, Before / after are refused" "Exact taps" "$rc" "$out"

# muggle-walk-close.sh refuses to archive/delete when check-muggle-report.py fails
bad_close="$muggle_walks/slot-1/2026-12-29-bad"
mkdir -p "$bad_close/screenshots" "$bad_close/shared-screenshots"
: > "$bad_close/screenshots/01-settings-bug.png"
: > "$bad_close/shared-screenshots/01-settings-home.png"
good_report > "$bad_close/report.md"
out=$(HOME="$muggle_home" AGENT_SCRATCH_ROOT="" bash "$here/muggle-walk-close.sh" slot-1 2026-12-29-bad 2>&1); rc=$?
expect_fail "R23: muggle-walk-close fails closed on verdict-word screenshot" "bug" "$rc" "$out"
if [ -d "$bad_close/shared-screenshots" ] && [ ! -e "$muggle_walks/archive/2026-12-29-bad" ]; then
  ok "R23: failed muggle-walk-close leaves walk and shared-screenshots untouched"
else
  bad "R23: failed muggle-walk-close leaves walk and shared-screenshots untouched" "disk mutated"
fi

# muggle-walk-close.sh succeeds on a valid walk
good_close="$muggle_walks/slot-1/2026-12-29-good"
mkdir -p "$good_close/screenshots" "$good_close/shared-screenshots"
: > "$good_close/screenshots/01-settings-before.png"
: > "$good_close/screenshots/02-settings-after.png"
: > "$good_close/shared-screenshots/01-settings-before.png"
good_report > "$good_close/report.md"
out=$(HOME="$muggle_home" AGENT_SCRATCH_ROOT="" bash "$here/muggle-walk-close.sh" slot-1 2026-12-29-good 2>&1); rc=$?
expect_pass "R23: muggle-walk-close archives valid walk" "archived" "$rc" "$out"

# ==============================================================================
# R24a: script/check-store-release-walk.sh
# ==============================================================================
rel_sha="0123456789abcdef0123456789abcdef01234567"
old_sha="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

c_empty="$work/walk-empty.json"
printf '[]\n' > "$c_empty"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_empty" 2>&1); rc=$?
expect_fail "R24a: store walk check fails when no UX-UI-WALK comment exists" "UX-UI-WALK" "$rc" "$out"

c_delta="$work/walk-delta.json"
jq -n --arg s "$rel_sha" '[{"body": ("UX-UI-WALK: PASS\nmode: delta\nplatform: ios\nsha: " + $s), "isMinimized": false}]' > "$c_delta"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_delta" 2>&1); rc=$?
expect_fail "R24a: store walk check refuses mode: delta" "mode: full" "$rc" "$out"

c_wrong_plat="$work/walk-wrong-plat.json"
jq -n --arg s "$rel_sha" '[{"body": ("UX-UI-WALK: PASS\nmode: full\nplatform: android\nsha: " + $s), "isMinimized": false}]' > "$c_wrong_plat"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_wrong_plat" 2>&1); rc=$?
expect_fail "R24a: store walk check refuses wrong platform" "ios" "$rc" "$out"

c_wrong_sha="$work/walk-wrong-sha.json"
jq -n --arg s "$old_sha" '[{"body": ("UX-UI-WALK: PASS\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": false}]' > "$c_wrong_sha"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_wrong_sha" 2>&1); rc=$?
expect_fail "R24a: store walk check refuses mismatched SHA" "$rel_sha" "$rc" "$out"

c_hold_after="$work/walk-hold-after.json"
jq -n --arg s "$rel_sha" '[
  {"body": ("UX-UI-WALK: PASS\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": false},
  {"body": ("UX-UI-WALK: HOLD\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": false}
]' > "$c_hold_after"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_hold_after" 2>&1); rc=$?
expect_fail "R24a: store walk check fails when later HOLD supersedes PASS" "HOLD" "$rc" "$out"

c_hold_short7="$work/walk-hold-short7.json"
jq -n --arg s "$rel_sha" --arg short "${rel_sha:0:7}" '[
  {"body": ("UX-UI-WALK: PASS\n\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": false},
  {"body": ("UX-UI-WALK: HOLD\n\nmode: full\nplatform: ios\nsha: " + $short), "isMinimized": false}
]' > "$c_hold_short7"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_hold_short7" 2>&1); rc=$?
expect_fail "R24a: store walk check fails when later 7-char short-SHA HOLD supersedes PASS" "HOLD" "$rc" "$out"

c_hold_short10="$work/walk-hold-short10.json"
jq -n --arg s "$rel_sha" --arg short "${rel_sha:0:10}" '[
  {"body": ("UX-UI-WALK: PASS\n\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": false},
  {"body": ("UX-UI-WALK: HOLD\n\nmode: full\nplatform: ios\nsha: " + $short), "isMinimized": false}
]' > "$c_hold_short10"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_hold_short10" 2>&1); rc=$?
expect_fail "R24a: store walk check fails when later 10-char short-SHA HOLD supersedes PASS" "HOLD" "$rc" "$out"

c_pass_short="$work/walk-pass-short.json"
jq -n --arg short "${rel_sha:0:7}" '[
  {"body": ("UX-UI-WALK: PASS\n\nmode: full\nplatform: ios\nsha: " + $short), "isMinimized": false}
]' > "$c_pass_short"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_pass_short" 2>&1); rc=$?
expect_fail "R24a: store walk check still rejects short-SHA PASS" "no matching UX-UI-WALK: PASS" "$rc" "$out"

c_min="$work/walk-minimized.json"
jq -n --arg s "$rel_sha" '[{"body": ("UX-UI-WALK: PASS\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": true}]' > "$c_min"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_min" 2>&1); rc=$?
expect_fail "R24a: store walk check ignores minimized PASS" "UX-UI-WALK" "$rc" "$out"

c_pass="$work/walk-pass.json"
jq -n --arg s "$rel_sha" '[
  {"body": ("UX-UI-WALK: HOLD\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": false},
  {"body": ("UX-UI-WALK: PASS\nmode: full\nplatform: ios\nsha: " + $s), "isMinimized": false}
]' > "$c_pass"
out=$(bash "$here/check-store-release-walk.sh" --platform ios --sha "$rel_sha" --comments-file "$c_pass" 2>&1); rc=$?
expect_pass "R24a: store walk check passes on latest matching mode: full PASS" "PASS" "$rc" "$out"

# Also verify --issue path using fake gh stub.
fake_gh_dir="$work/fake-gh-bin"
mkdir -p "$fake_gh_dir"
cat > "$fake_gh_dir/gh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = issue ] && [ "\${2:-}" = view ]; then
  printf '{"comments": %s}\n' "\$(cat "$c_pass")"
  exit 0
fi
exit 1
EOF
chmod +x "$fake_gh_dir/gh"
out=$(PATH="$fake_gh_dir:$PATH" bash "$here/check-store-release-walk.sh" --repo example/repo --issue 77 --platform ios --sha "$rel_sha" 2>&1); rc=$?
expect_pass "R24a: store walk check reads comments via gh issue view" "PASS" "$rc" "$out"

# ==============================================================================
# R24b: script/check-approval-preflight.sh
# ==============================================================================
now_ts=1800000000

out=$(bash "$here/check-approval-preflight.sh" --file "$work/missing-approval.json" --min-ttl 300 --now "$now_ts" 2>&1); rc=$?
expect_fail "R24b: approval preflight fails on missing file" "not found" "$rc" "$out"

printf 'not-json\n' > "$work/bad-approval.json"
out=$(bash "$here/check-approval-preflight.sh" --file "$work/bad-approval.json" --min-ttl 300 --now "$now_ts" 2>&1); rc=$?
expect_fail "R24b: approval preflight fails on malformed JSON" "invalid" "$rc" "$out"

jq -n --argjson exp $((now_ts - 10)) '{"scope":"host","target":null,"created_at":($exp-1800),"expires_at":$exp}' > "$work/expired.json"
out=$(bash "$here/check-approval-preflight.sh" --file "$work/expired.json" --min-ttl 300 --scope host --now "$now_ts" 2>&1); rc=$?
expect_fail "R24b: approval preflight fails on expired approval" "expired" "$rc" "$out"

jq -n --argjson exp $((now_ts + 120)) '{"scope":"host","target":null,"created_at":($exp-1800),"expires_at":$exp}' > "$work/short-ttl.json"
out=$(bash "$here/check-approval-preflight.sh" --file "$work/short-ttl.json" --min-ttl 300 --scope host --now "$now_ts" 2>&1); rc=$?
expect_fail "R24b: approval preflight fails when remaining TTL is below --min-ttl" "TTL" "$rc" "$out"

jq -n --argjson exp $((now_ts + 900)) '{"scope":"promote","target":null,"created_at":($exp-1800),"expires_at":$exp}' > "$work/wrong-scope.json"
out=$(bash "$here/check-approval-preflight.sh" --file "$work/wrong-scope.json" --min-ttl 300 --scope host --now "$now_ts" 2>&1); rc=$?
expect_fail "R24b: approval preflight fails on scope mismatch" "scope" "$rc" "$out"

jq -n --argjson exp $((now_ts + 900)) '{"scope":"host","target":null,"created_at":($exp-1800),"expires_at":$exp}' > "$work/good-approval.json"
out=$(bash "$here/check-approval-preflight.sh" --file "$work/good-approval.json" --min-ttl 300 --scope host --now "$now_ts" 2>&1); rc=$?
expect_pass "R24b: approval preflight passes with sufficient TTL and matching scope" "ok" "$rc" "$out"

jq -n --argjson exp1 $((now_ts + 60)) --argjson exp2 $((now_ts + 1200)) \
  '{"approvals":[{"scope":"promote","target":null,"expires_at":$exp1},{"scope":"host","target":"prod-1","expires_at":$exp2}]}' > "$work/list-approval.json"
out=$(bash "$here/check-approval-preflight.sh" --file "$work/list-approval.json" --min-ttl 300 --scope host --target prod-1 --now "$now_ts" 2>&1); rc=$?
expect_pass "R24b: approval preflight passes on approvals[] list entry" "ok" "$rc" "$out"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
