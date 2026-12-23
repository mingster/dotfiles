#!/usr/bin/env bash
# Proving suite for Verdict history preservation (issue #416).
# Real git, fake gh and orca from the shared fixture; nothing leaves the temp dir.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/merge-fixture.sh
. "$here/tests/lib/merge-fixture.sh"
mf_setup; trap mf_teardown EXIT
# shellcheck source=lib/asdf-pin.sh
. "$here/tests/lib/asdf-pin.sh"
export HOME="$MF_DIR/home" ORCA_CLI_COMMAND="$MF_BIN/orca" MF_TOPLEVEL="$MF_DIR/home/orca/workspaces/proj/lead-x"
mkdir -p "$MF_TOPLEVEL" "$HOME/.config/dotfiles"
# ship.sh refuses when the name pattern file is missing, and the temp HOME has none. Made-up token.
export NO_PROJECT_NAMES_FILE="$HOME/.config/dotfiles/project-names.pattern"
echo 'zorkmid' >"$NO_PROJECT_NAMES_FILE"
printf '#!/usr/bin/env bash\nexit 0\n' > "$MF_BIN/cleanup"; chmod +x "$MF_BIN/cleanup"
mf_orca_add_run run_a
mf_orca_add_worker run_a ctx_verify completed /w/v
mf_orca_add_worker run_a ctx_verify2 completed /w/v2
mf_orca_add_worker run_a ctx_author completed /w/a
cd "$MF_REPO" || exit 1

pass=0 fail=0
ok() { echo "ok   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
say() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2${3:+ ($3)}"; fi; }

body=$'## Verification\n- Passed.\n\nBuilder: agent=cursor model=grok-4.7-high\n\n## Self-check\n$ bash script/checks-local.sh\nexit 0'
green='[{"name":"script-tests","status":"COMPLETED","conclusion":"SUCCESS"}]'
new_pr() {
  mf_pr_add "$1" "vh$1" "$body" "script/vh$1.sh"
  local f="$MF_GH_DIR/pr-$1.json"
  jq --argjson c "$green" '.statusCheckRollup = $c' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  jq -r .headRefOid "$f"
}
post_checks() { gh pr comment "$1" --repo example/repo --body "Checks: PASS head=$2" >/dev/null; }
verdict() { bash "$here/post-verdict.sh" --repo example/repo --pr "$@" --agent claude --model opus 2>&1; }
merge() { bash "$here/ship.sh" --repo example/repo --pr "$1" "${@:3}" 2>&1; }
set_comment_url() {
  local pr=$1 idx=$2 url=$3
  local f="$MF_GH_DIR/pr-$pr.json"
  jq --argjson i "$idx" --arg u "$url" '.comments[$i].url = $u' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# 1. Proving requirement: zero PATCH or DELETE calls plus one linked correction
h=$(new_pr 51); post_checks 51 "$h"
# Initial malformed Verdict
verdict 51 --result PASS --head "$h" --verifier ctx_verify --author unknown >/dev/null
orig_url="https://example.test/pull/51#issuecomment-1"
set_comment_url 51 1 "$orig_url"

# Publish linked correction with original comment identity
out=$(verdict 51 --result PASS --head "$h" --verifier ctx_verify --author ctx_author --correction "$orig_url"); code=$?
say "$code" "post-verdict publishes linked correction" "$out"

# Assert zero PATCH/DELETE calls occurred in GitHub log
if grep -iE '(PATCH|DELETE)' "$MF_GH_LOG"; then
  bad "found PATCH or DELETE in gh log"
else
  ok "zero PATCH/DELETE calls in gh log"
fi

# Assert comment history is preserved: both original and correction exist
comment_count=$(jq '.comments | length' "$MF_GH_DIR/pr-51.json")
if [ "$comment_count" -eq 3 ]; then
  ok "history preserved: Checks + original + correction present"
else
  bad "expected 3 comments, got $comment_count"
fi

# Assert the correction comment links to original comment identity
last_comment=$(jq -r '.comments[-1].body' "$MF_GH_DIR/pr-51.json")
if grep -qxF "Correction: $orig_url" <<<"$last_comment"; then
  ok "correction is linked to original comment identity"
else
  bad "missing linked correction: $last_comment"
fi

# 2. Exact-head acceptance under canonical policy
out=$(merge 51 "$h"); code=$?
if [ "$code" -eq 0 ] && grep -q '^shipped' <<<"$out"; then
  ok "exact-head acceptance merges with corrected Verdict"
else
  bad "merge failed: $out"
fi

# 3. History preservation: a FAIL stays in history; the newest Verdict decides
h2=$(new_pr 52); post_checks 52 "$h2"
verdict 52 --result FAIL --head "$h2" --verifier ctx_verify --author ctx_author --command "bash script/tests/verdict-history.test.sh" --notes "- [ ] keep the FAIL in history" >/dev/null
out=$(merge 52 "$h2"); code=$?
if [ "$code" -ne 0 ]; then
  ok "FAIL Verdict blocks the merge"
else
  bad "FAIL was bypassed: $out"
fi
verdict 52 --result PASS --head "$h2" --verifier ctx_verify2 --author ctx_author >/dev/null
out=$(merge 52 "$h2"); code=$?
if [ "$code" -eq 0 ] && grep -q '^shipped' <<<"$out" && [ "$(jq '[.comments[].body | select(startswith("Verdict: FAIL"))] | length' "$MF_GH_DIR/pr-52.json")" -eq 1 ]; then
  ok "newer PASS lands the PR and the FAIL stays in history"
else
  bad "newer PASS merge failed: $out"
fi

# 4. Stale heads fail closed
h3=$(new_pr 53); post_checks 53 "$h3"
verdict 53 --result PASS --head "$h3" --verifier ctx_verify --author ctx_author >/dev/null
# Advance branch with new commit (stale head); the Verdict head match is what refuses
echo "new work" >> "$MF_REPO/stale.txt"
git -C "$MF_REPO" checkout -q "vh53"
git -C "$MF_REPO" add "stale.txt"
git -C "$MF_REPO" commit -q -m "stale work"
git -C "$MF_REPO" push -q -f origin "vh53"
git -C "$MF_REPO" checkout -q main
new_h=$(git -C "$MF_REPO" rev-parse "vh53")
jq --arg nh "$new_h" --arg oh "$h3" '.headRefOid = $nh | .body |= sub($oh; $nh)' "$MF_GH_DIR/pr-53.json" > "$MF_GH_DIR/pr-53.json.tmp" && mv "$MF_GH_DIR/pr-53.json.tmp" "$MF_GH_DIR/pr-53.json"
post_checks 53 "$new_h"
out=$(merge 53 "$new_h"); code=$?
if [ "$code" -ne 0 ] && grep -q 'patch-id does not match' <<<"$out"; then
  ok "stale head fails closed"
else
  bad "stale head accepted: $out"
fi

# 5. "test not run" stays pending
h6=$(new_pr 56)
jq '.statusCheckRollup = []' "$MF_GH_DIR/pr-56.json" > "$MF_GH_DIR/pr-56.json.tmp" && mv "$MF_GH_DIR/pr-56.json.tmp" "$MF_GH_DIR/pr-56.json"
verdict 56 --result PASS --head "$h6" --verifier ctx_verify --author ctx_author >/dev/null
out=$(merge 56 "$h6"); code=$?
if [ "$code" -ne 0 ] && grep -q 'no checks reported' <<<"$out"; then
  ok "test not run stays pending"
else
  bad "untested PR merged: $out"
fi

# Final check: across entire suite, zero PATCH or DELETE calls
if grep -iE '(PATCH|DELETE)' "$MF_GH_LOG"; then
  bad "found PATCH or DELETE in gh log at end of suite"
else
  ok "zero PATCH or DELETE calls across all tests"
fi

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
