#!/usr/bin/env bash
# Tests that script/check-builder-review.sh accepts a qa Verdict PASS or PASS+NOTES at the exact head (#2931), the same
# Verdict that makes pr-review.sh say "head already reviewed" (its half is in pr-review.test.sh, part_carry).
# A fake gh answers `pr view` from $FAKE_PR_JSON and `pr diff` from $FAKE_PR_DIFF.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME" "$TMP/bin"
cat >"$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "pr diff") cat "$FAKE_PR_DIFF" ;;
  "pr view") cat "$FAKE_PR_JSON" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH" FAKE_PR_JSON="$TMP/pr.json" FAKE_PR_DIFF="$TMP/diff.txt"
printf 'diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-old\n+new\n' >"$FAKE_PR_DIFF"
pid=$(git patch-id --verbatim <"$FAKE_PR_DIFF" | awk 'NF { print $1; exit }')
HEAD=1111111111111111111111111111111111111111
OLD=2222222222222222222222222222222222222222
who="verifier=ctx_v author=ctx_a agent=grok model=grok-5"
failed=0

# expect <exit code> <what> <comment body>...   A body that starts with "EDITED " is an edited comment, "MINIMIZED " a hidden one.
expect() {
  local want=$1 what=$2 out rc=0; shift 2
  jq -n --arg h "$HEAD" '{number: 7, state: "OPEN", headRefOid: $h, comments: [$ARGS.positional[]
    | {body: (ltrimstr("EDITED ") | ltrimstr("MINIMIZED ")), includesCreatedEdit: startswith("EDITED "), isMinimized: startswith("MINIMIZED ")}]}' --args "$@" >"$FAKE_PR_JSON"
  out=$(bash "$ROOT/script/check-builder-review.sh" 7 "$HEAD" 2>&1) || rc=$?
  if [ "$rc" -eq "$want" ]; then echo "ok   $what"; else failed=1; echo "FAIL $what (rc=$rc, $out)"; fi
}

expect 0 "Verdict PASS at the head" "Verdict: PASS head=$HEAD $who"
expect 0 "Verdict PASS+NOTES at the head" "Verdict: PASS+NOTES head=$HEAD $who
Command: x"
expect 0 "a Verdict PASS after a Verdict FAIL" "Verdict: FAIL head=$HEAD $who" "Verdict: PASS head=$HEAD $who"
expect 0 "a Verdict PASS at the head after a Review FAIL of the same patch at an older head" \
  "Review: FAIL head=$OLD model=sonnet patch=$pid" "Verdict: PASS head=$HEAD $who"
expect 0 "a Review PASS after a Verdict FAIL" "Verdict: FAIL head=$HEAD $who" "Review: PASS head=$HEAD model=sonnet"
expect 0 "a Verdict PASS after an empty comment" "" "Verdict: PASS head=$HEAD $who"
expect 0 "a Verdict PASS before an empty comment" "Verdict: PASS head=$HEAD $who" ""
expect 0 "a Verdict PASS with CRLF line endings" "Verdict: PASS head=$HEAD $who"$'\r\n'"Command: x"$'\r\n'
expect 0 "a Review PASS after an empty comment" "" "Review: PASS head=$HEAD model=sonnet"
expect 0 "a tagged Verdict PASS at the head" "Verdict: PASS head=$HEAD $who same-family-different-model"
expect 0 "a tagged Verdict PASS+NOTES at the head" "Verdict: PASS+NOTES head=$HEAD $who same-family-different-model
Command: x"
expect 0 "a tagged Verdict PASS after a tagged Verdict FAIL" \
  "Verdict: FAIL head=$HEAD $who same-family-different-model" "Verdict: PASS head=$HEAD $who same-family-different-model"

expect 1 "Verdict FAIL at the head" "Verdict: FAIL head=$HEAD $who"
expect 1 "a tagged Verdict FAIL at the head" "Verdict: FAIL head=$HEAD $who same-family-different-model"
expect 1 "a Verdict PASS at another head" "Verdict: PASS head=$OLD $who"
expect 1 "a tagged Verdict PASS at another head" "Verdict: PASS head=$OLD $who same-family-different-model"
expect 1 "a later Verdict FAIL cancels a Verdict PASS" "Verdict: PASS head=$HEAD $who" "Verdict: FAIL head=$HEAD $who"
expect 1 "a later tagged Verdict FAIL cancels a Verdict PASS" "Verdict: PASS head=$HEAD $who" "Verdict: FAIL head=$HEAD $who same-family-different-model"
expect 1 "a later tagged Verdict FAIL cancels a tagged Verdict PASS" "Verdict: PASS head=$HEAD $who same-family-different-model" "Verdict: FAIL head=$HEAD $who same-family-different-model"
expect 1 "a later tagged Verdict FAIL without agent and model cancels a Verdict PASS" \
  "Verdict: PASS head=$HEAD $who" "Verdict: FAIL head=$HEAD verifier=ctx_v author=ctx_a same-family-different-model"
expect 1 "a later edited Verdict FAIL cancels a Verdict PASS" "Verdict: PASS head=$HEAD $who" "EDITED Verdict: FAIL head=$HEAD $who"
expect 1 "an edited Verdict PASS" "EDITED Verdict: PASS head=$HEAD $who"
expect 1 "an edited tagged Verdict PASS" "EDITED Verdict: PASS head=$HEAD $who same-family-different-model"
expect 1 "a minimized Verdict PASS" "MINIMIZED Verdict: PASS head=$HEAD $who"
expect 1 "a minimized tagged Verdict PASS" "MINIMIZED Verdict: PASS head=$HEAD $who same-family-different-model"
expect 1 "a minimized Verdict PASS+NOTES" "MINIMIZED Verdict: PASS+NOTES head=$HEAD $who"
expect 1 "a later minimized Verdict FAIL cancels a Verdict PASS" "Verdict: PASS head=$HEAD $who" "MINIMIZED Verdict: FAIL head=$HEAD $who"
expect 1 "a later CRLF Verdict FAIL cancels a Verdict PASS" "Verdict: PASS head=$HEAD $who" "Verdict: FAIL head=$HEAD $who"$'\r\n'"Command: x"
expect 1 "only an empty comment" ""
expect 1 "a secops-finops Verdict PASS" "Verdict: PASS head=$HEAD $who role=secops-finops"
expect 1 "a Verdict PASS with an unknown extra last word" "Verdict: PASS head=$HEAD $who extra-word"
expect 1 "a tagged Verdict PASS with a trailing extra word" "Verdict: PASS head=$HEAD $who same-family-different-model extra"
expect 1 "a Verdict PASS with the tag repeated twice" "Verdict: PASS head=$HEAD $who same-family-different-model same-family-different-model"
expect 1 "a Verdict PASS with no verifier agent and model" "Verdict: PASS head=$HEAD verifier=ctx_v author=ctx_a"
expect 1 "a tagged Verdict PASS with no verifier agent and model" "Verdict: PASS head=$HEAD verifier=ctx_v author=ctx_a same-family-different-model"
expect 1 "a Verdict PASS by the author" "Verdict: PASS head=$HEAD verifier=ctx_a author=ctx_a agent=grok model=grok-5"
expect 1 "a tagged Verdict PASS by the author" "Verdict: PASS head=$HEAD verifier=ctx_a author=ctx_a agent=grok model=grok-5 same-family-different-model"
expect 1 "a quoted Verdict PASS" "> Verdict: PASS head=$HEAD $who"
expect 1 "a Review FAIL at the head stands beside a Verdict PASS" "Review: FAIL head=$HEAD model=sonnet" "Verdict: PASS head=$HEAD $who"

exit "$failed"
