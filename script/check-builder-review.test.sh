#!/usr/bin/env bash
# Tests for script/check-builder-review.sh (#1675). A fake gh answers `pr view` from $FAKE_PR_JSON.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
SCRIPT="$ROOT/script/check-builder-review.sh"
TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME" "$TMP/bin"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

cat >"$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
if [ "$1 $2" = "pr diff" ]; then [ -f "$FAKE_PR_DIFF" ] || exit 1; cat "$FAKE_PR_DIFF"; exit 0; fi
[ "$1 $2" = "pr view" ] || exit 1
[ -f "$FAKE_PR_JSON" ] || exit 1
cat "$FAKE_PR_JSON"
GH
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH" FAKE_PR_JSON="$TMP/pr.json" FAKE_PR_DIFF="$TMP/diff.txt"
HEAD=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222

pr_json() { # <comment body>...
  jq -n --arg h "$HEAD" '{number: 7, headRefOid: $h, comments: [$ARGS.positional[] | {body: .}]}' --args "$@" >"$FAKE_PR_JSON"
}
run() { out=$(bash "$SCRIPT" "$@" 2>&1); rc=$?; }

pr_json "looks fine to me"
run 7 "$HEAD"
if [ "$rc" -ne 0 ] && grep -qF "bash ~/dotfiles/script/pr-review.sh 7 $HEAD" <<<"$out"; then ok "no Review comment fails and prints the fix command"; else bad "no comment (rc=$rc, $out)"; fi

pr_json "Review: PASS head=$OLD model=sonnet"
run 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "PASS for an older head fails" || bad "older head passed"

pr_json "Review: FAIL head=$HEAD model=sonnet"
run 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "FAIL at the head fails" || bad "FAIL passed"

pr_json "> Review: PASS head=$HEAD model=sonnet quoted"
run 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "a quoted PASS line fails" || bad "quoted passed"

pr_json "Review: PASS head=$HEAD model=sonnet
Findings: none"
run 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "PASS at the head passes" || bad "PASS at head (rc=$rc, $out)"

pr_json "Review: PASS head=$HEAD model=sonnet" "Review: FAIL head=$HEAD model=sonnet"
run 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "a later FAIL at the same head cancels an earlier PASS" || bad "later FAIL ignored"
pr_json "Review: FAIL head=$HEAD model=sonnet" "Review: PASS head=$HEAD model=sonnet"
run 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "a later PASS after a FAIL passes" || bad "later PASS (rc=$rc, $out)"

pr_json "Review: PASS head=$HEAD model=sonnet"
run 7 "${HEAD:0:12}"
[ "$rc" -eq 0 ] && ok "a short sha prefix of the head passes" || bad "short sha (rc=$rc, $out)"

pr_json "Review: PASS head=$HEAD model=sonnet"
run --worktree "$TMP"
[ "$rc" -eq 0 ] && ok "worktree mode resolves the PR and head" || bad "worktree mode (rc=$rc, $out)"

pr_json "nothing"
run --worktree "$TMP"
if [ "$rc" -ne 0 ] && grep -qF "pr-review.sh 7 $HEAD" <<<"$out"; then ok "worktree mode without a Review fails with the fix command"; else bad "worktree fail (rc=$rc, $out)"; fi

# #2248: a rebase keeps the patch id, so a PASS at the pre-rebase head still counts for the same change.
DIFF_A='diff --git a/f b/f
--- a/f
+++ b/f
@@ -1 +1 @@
-old
+new
'
DIFF_B='diff --git a/f b/f
--- a/f
+++ b/f
@@ -1 +1 @@
-old
+other
'
pid_of() { printf '%s' "$1" | git patch-id --verbatim | awk 'NF { print $1; exit }'; }
printf '%s' "$DIFF_A" >"$FAKE_PR_DIFF"
pr_json "Review: PASS head=$OLD model=sonnet patch=$(pid_of "$DIFF_A")"
run 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "PASS at a pre-rebase head with the same patch id passes" || bad "same patch id (rc=$rc, $out)"

printf '%s' "$DIFF_B" >"$FAKE_PR_DIFF"
run 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "a different patch id with no PASS at the head is refused" || bad "different patch id passed"

printf '%s' "$DIFF_A" >"$FAKE_PR_DIFF"
pr_json "Review: PASS head=$OLD model=sonnet patch=$(pid_of "$DIFF_A")" "Review: FAIL head=$HEAD model=sonnet"
run 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "a later FAIL at the head cancels a same patch id PASS" || bad "later FAIL ignored by patch match"

# #2918: a PR GitHub reports as MERGED settles with or without a PASS at its final head; an OPEN one needs the PASS.
pr_state_json() { # <state> <comment body>...
  local st=$1; shift
  jq -n --arg h "$HEAD" --arg s "$st" '{number: 7, headRefOid: $h, state: $s, comments: [$ARGS.positional[] | {body: .}]}' --args "$@" >"$FAKE_PR_JSON"
}
pr_state_json MERGED "Review: PASS head=$OLD model=sonnet patch=$(pid_of "$DIFF_A")"
run 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "a merged PR with a same patch id PASS passes" || bad "merged same patch id (rc=$rc, $out)"

pr_state_json MERGED "looks fine to me"
run 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "a merged PR with no PASS passes" || bad "merged PR without PASS (rc=$rc, $out)"
run --worktree "$TMP"
[ "$rc" -eq 0 ] && ok "worktree mode: a merged PR with no PASS passes" || bad "worktree merged PR (rc=$rc, $out)"

# The final head is a merge-with-main commit, so the only PASS names the head before it.
rm -f "$FAKE_PR_DIFF"
pr_state_json MERGED "Review: PASS head=$OLD model=sonnet"
run 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "a merged PR with a PASS only at an older head passes" || bad "merged older PASS (rc=$rc, $out)"

pr_state_json OPEN "Review: PASS head=$OLD model=sonnet"
run 7 "$HEAD"
if [ "$rc" -eq 1 ] && grep -qF "pr-review.sh 7 $HEAD" <<<"$out"; then ok "an open PR with a PASS only at an older head is refused"; else bad "open older PASS (rc=$rc, $out)"; fi

# The merged state comes from GitHub's state field, never from comment text.
pr_state_json OPEN "state: MERGED" "Verdict: PASS head=$HEAD"
run 7 "$HEAD"
[ "$rc" -eq 1 ] && ok "an open PR whose comments claim MERGED is refused" || bad "comment text passed as merged (rc=$rc, $out)"
printf '%s' "$DIFF_A" >"$FAKE_PR_DIFF"

# A PR closed without merging ships nothing, so its builder may settle.
pr_state_json CLOSED "looks fine to me"
run 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "a closed unmerged PR with no PASS passes" || bad "closed PR (rc=$rc, $out)"

# #2248: outcome blocked settles without a Review PASS; any other outcome still needs one.
pr_state_json OPEN "looks fine to me"
run --outcome blocked 7 "$HEAD"
[ "$rc" -eq 0 ] && ok "outcome blocked passes without a Review PASS" || bad "blocked (rc=$rc, $out)"
run --outcome succeeded 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "outcome succeeded with no PASS is refused" || bad "succeeded without PASS passed"
printf '%s' "$DIFF_B" >"$FAKE_PR_DIFF"
pr_state_json OPEN "Review: PASS head=$OLD model=sonnet patch=$(pid_of "$DIFF_A")"
run --outcome succeeded 7 "$HEAD"
[ "$rc" -ne 0 ] && ok "outcome succeeded with no PASS at the head and a different patch id is refused" || bad "different patch id passed with outcome"

rm -f "$FAKE_PR_JSON" "$FAKE_PR_DIFF"
run --worktree "$TMP"
[ "$rc" -eq 0 ] && ok "worktree with no PR passes (nothing to review)" || bad "no PR (rc=$rc, $out)"

run
[ "$rc" -eq 2 ] && ok "no arguments is a usage error" || bad "usage (rc=$rc)"

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
