#!/usr/bin/env bash
# Hermetic tests for script/ship.sh (ticket T3, issue #717).
# Verdict and Checks basics, the PR body gate, board status, --mechanical, and the docs, tier 0, wording, size:S and
# size:M lanes. The other parts are ship-verdicts.test.sh and ship-generated-copies.test.sh (#2900).
# script/pr-body-gate.py selects only this file.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/ship-fixture.sh disable=SC1091
. "$here/tests/lib/ship-fixture.sh"

# 1. PASS at head merges with --squash --match-head-commit and reads back MERGED
mf_pr_add 1 feat-pass "Body"
h1=$(jq -r .headRefOid "$MF_GH_DIR/pr-1.json")
mf_self_review 1 "$h1"
set_checks 1 "$green_checks"
post_verdict 1 PASS "$h1"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 1\ as\ [0-9a-f]{40}$ ]] \
  && grep -q "gh pr merge 1 --repo example/repo --squash --match-head-commit $h1" "$MF_GH_LOG" \
  && [ "$(jq -r .state "$MF_GH_DIR/pr-1.json")" = MERGED ]; then
  ok "PASS at head merges and reads back"
else
  bad "PASS at head merges and reads back" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 2. Verdict at an older head with the same patch-id merges
"$MF_REAL_GIT" -C "$MF_REPO" fetch -q origin
mf_pr_add 2 feat-rebase "Body"
old_h2=$(jq -r .headRefOid "$MF_GH_DIR/pr-2.json")
"$MF_REAL_GIT" -C "$MF_REPO" checkout -q -B main origin/main
echo unrelated > "$MF_REPO/unrelated-main.txt"
"$MF_REAL_GIT" -C "$MF_REPO" add unrelated-main.txt
"$MF_REAL_GIT" -C "$MF_REPO" commit -q -m "advance main"
"$MF_REAL_GIT" -C "$MF_REPO" push -q origin main
"$MF_REAL_GIT" -C "$MF_REPO" fetch -q origin
new_base=$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse origin/main)
"$MF_REAL_GIT" -C "$MF_REPO" checkout -q -B feat-rebase "$new_base"
"$MF_REAL_GIT" -C "$MF_REPO" cherry-pick "$old_h2" >/dev/null
"$MF_REAL_GIT" -C "$MF_REPO" push -q -f origin feat-rebase
"$MF_REAL_GIT" -C "$MF_REPO" checkout -q main
new_h2=$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse feat-rebase)
jq --arg h "$new_h2" --arg b "$new_base" '.headRefOid = $h | .baseRefOid = $b' "$MF_GH_DIR/pr-2.json" > "$MF_GH_DIR/pr-2.tmp" && mv "$MF_GH_DIR/pr-2.tmp" "$MF_GH_DIR/pr-2.json"
mf_self_review 2 "$new_h2"
set_checks 2 "$green_checks"
post_verdict 2 "PASS+NOTES" "$old_h2"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 2
if [ "$old_h2" != "$new_h2" ] && [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 2\ as\ [0-9a-f]{40}$ ]] \
  && grep -q "gh pr merge 2 --repo example/repo --squash --match-head-commit $new_h2" "$MF_GH_LOG"; then
  ok "verdict at an older head with the same patch id merges"
else
  bad "verdict at an older head with the same patch id merges" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 3. Different patch-id refuses
mf_pr_add 3 feat-diff "Body"
old_h3=$(jq -r .headRefOid "$MF_GH_DIR/pr-3.json")
"$MF_REAL_GIT" -C "$MF_REPO" checkout -q feat-diff
echo changed >> "$MF_REPO/feat-diff.txt"
"$MF_REAL_GIT" -C "$MF_REPO" commit -q -am "change patch"
"$MF_REAL_GIT" -C "$MF_REPO" push -q -f origin feat-diff
"$MF_REAL_GIT" -C "$MF_REPO" checkout -q main
new_h3=$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse feat-diff)
jq --arg h "$new_h3" '.headRefOid = $h' "$MF_GH_DIR/pr-3.json" > "$MF_GH_DIR/pr-3.tmp" && mv "$MF_GH_DIR/pr-3.tmp" "$MF_GH_DIR/pr-3.json"
mf_self_review 3 "$new_h3"
set_checks 3 "$green_checks"
post_verdict 3 PASS "$old_h3"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 3
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -qi "patch-id" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "different patch id refuses"
else
  bad "different patch id refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 4. FAIL verdict refuses
mf_pr_add 4 feat-fail "Body"
h4=$(jq -r .headRefOid "$MF_GH_DIR/pr-4.json")
set_checks 4 "$green_checks"
post_verdict 4 PASS "$h4"
post_verdict 4 FAIL "$h4"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 4
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -q "FAIL" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "FAIL refuses"
else
  bad "FAIL refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 5. Pending check refuses
mf_pr_add 5 feat-pending "Body"
h5=$(jq -r .headRefOid "$MF_GH_DIR/pr-5.json")
set_checks 5 '[{"name":"script-tests","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"shellcheck","status":"IN_PROGRESS","conclusion":null}]'
post_verdict 5 PASS "$h5"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 5
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -qi "check" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "pending check refuses"
else
  bad "pending check refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 6. No verdict refuses
mf_pr_add 6 feat-noverdict "Body"
set_checks 6 "$green_checks"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 6
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -qi "verdict" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "no verdict refuses"
else
  bad "no verdict refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 7. Merge read-back not MERGED fails
mf_pr_add 7 feat-readback "Body"
h7=$(jq -r .headRefOid "$MF_GH_DIR/pr-7.json")
mf_self_review 7 "$h7"
set_checks 7 "$green_checks"
post_verdict 7 PASS "$h7"
rm -f "$MF_DIR/orca-called"
mkdir -p "$MF_DIR/noop-merge"
cat > "$MF_DIR/noop-merge/gh" <<EOS
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr merge" ]; then
  echo "gh \$*" >> "$MF_GH_LOG"
  exit 0
fi
exec "$MF_BIN/gh" "\$@"
EOS
chmod +x "$MF_DIR/noop-merge/gh"
: > "$MF_GH_LOG"
SHIP_OUT=$(PATH="$MF_DIR/noop-merge:$PATH" bash "$here/ship.sh" --repo example/repo --pr 7 2>&1)
SHIP_RC=$?
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -q "not MERGED" <<<"$SHIP_OUT" && [ ! -e "$MF_DIR/orca-called" ]; then
  ok "merge read back not MERGED fails and leaves the board status alone"
else
  bad "merge read back not MERGED fails and leaves the board status alone" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 8. Owner-only path without approval refuses
mf_pr_add 8 feat-protected "Body" .claude/hooks/guard-bash.py
h8=$(jq -r .headRefOid "$MF_GH_DIR/pr-8.json")
mf_self_review 8 "$h8"
set_checks 8 "$green_checks"
gh pr comment 8 --repo example/repo --body "Review: PASS head=$h8 model=opus" >/dev/null
post_verdict 8 PASS "$h8"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 8
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -q "waits for the owner" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "protected path without approval refuses"
else
  bad "protected path without approval refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 8b. A role file needs no Owner-approved trailer (owner decision 2026-11-28)
mf_pr_add 83 feat-role-file "Body" .claude/agents/example.md
h83=$(jq -r .headRefOid "$MF_GH_DIR/pr-83.json")
mf_self_review 83 "$h83"
set_checks 83 "$green_checks"
post_verdict 83 PASS "$h83"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 83
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 83 " "$MF_GH_LOG"; then
  ok "a role file merges on a passing Verdict with no Owner-approved trailer"
else
  bad "a role file merges on a passing Verdict with no Owner-approved trailer" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 8c. Former monotonic_guard paths merge on green Checks and Verdict PASS without Owner-approved:, while owner_only_path files still refuse (#3405)
mg_n=34050
for p in script/team-audit.sh script/check-pipeline-regression.sh script/check-pipeline-sla.py .agents/ratchets.json; do
  mg_n=$((mg_n + 1))
  mf_pr_add "$mg_n" "feat-nomono-$mg_n" "Body" "$p"
  h_mg=$(jq -r .headRefOid "$MF_GH_DIR/pr-$mg_n.json")
  mf_self_review "$mg_n" "$h_mg"
  set_checks "$mg_n" "$green_checks"
  gh pr comment "$mg_n" --repo example/repo --body "Review: PASS head=$h_mg model=opus" >/dev/null
  post_verdict "$mg_n" PASS "$h_mg"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$mg_n"
  if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge $mg_n " "$MF_GH_LOG"; then
    ok "$p merges without Owner-approved trailer after monotonic_guard removal"
  else
    bad "$p merges without Owner-approved trailer after monotonic_guard removal" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
done
for p in bin/owner-approve.sh script/lib/protected-paths.sh script/agent-hooks/guard.sh example.rules; do
  mg_n=$((mg_n + 1))
  mf_pr_add "$mg_n" "feat-owneronly-$mg_n" "Body" "$p"
  h_mg=$(jq -r .headRefOid "$MF_GH_DIR/pr-$mg_n.json")
  mf_self_review "$mg_n" "$h_mg"
  set_checks "$mg_n" "$green_checks"
  gh pr comment "$mg_n" --repo example/repo --body "Review: PASS head=$h_mg model=opus" >/dev/null
  post_verdict "$mg_n" PASS "$h_mg"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$mg_n"
  if [ "$SHIP_RC" -ne 0 ] && grep -q "waits for the owner" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
    ok "owner_only_path $p still waits for the owner"
  else
    bad "owner_only_path $p still waits for the owner" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
done

# 9. --dry-run merges nothing
mf_pr_add 9 feat-dry "Body"
h9=$(jq -r .headRefOid "$MF_GH_DIR/pr-9.json")
mf_self_review 9 "$h9"
set_checks 9 "$green_checks"
post_verdict 9 PASS "$h9"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 9 --dry-run
if [ "$SHIP_RC" -eq 0 ] && grep -qi "dry-run" <<<"$SHIP_OUT" \
  && ! grep -q "^shipped PR" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG" \
  && [ "$(jq -r .state "$MF_GH_DIR/pr-9.json")" = OPEN ]; then
  ok "--dry-run merges nothing"
else
  bad "--dry-run merges nothing" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 10. Verifier with the same agent and model as the builder refuses
mf_pr_add 10 feat-same-pair "Body"
h10=$(jq -r .headRefOid "$MF_GH_DIR/pr-10.json")
mf_self_review 10 "$h10" claude/opus
set_checks 10 "$green_checks"
post_verdict 10 PASS "$h10"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 10
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -Fq "verifier claude/opus is the same agent and model as the builder" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "same agent and model as the builder refuses"
else
  bad "same agent and model as the builder refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Same family without the Verdict tag refuses. The tag plus a different model ships. Exact pair still refuses with the tag.
mf_pr_add 3018 feat-same-family "Body"
h3018=$(jq -r .headRefOid "$MF_GH_DIR/pr-3018.json")
mf_self_review 3018 "$h3018" claude/sonnet
set_checks 3018 "$green_checks"
post_verdict 3018 PASS "$h3018"
run_ship --repo example/repo --pr 3018
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "same model family" <<<"$SHIP_OUT" && ! grep -Fq "same agent and model" <<<"$SHIP_OUT"; then
  ok "same model family without the tag refuses"
else
  bad "same model family without the tag refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

mf_pr_add 3030 feat-family-tag "Body"
h3030=$(jq -r .headRefOid "$MF_GH_DIR/pr-3030.json")
mf_self_review 3030 "$h3030" claude/sonnet
set_checks 3030 "$green_checks"
gh pr comment 3030 --repo example/repo --body "$(printf 'Verdict: PASS head=%s verifier=ctx_verifier author=ctx_author agent=claude model=opus\nTag: same-family-different-model\n' "$h3030")" >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 3030
if [ "$SHIP_RC" -eq 0 ] && grep -q '^shipped PR' <<<"$SHIP_OUT"; then
  ok "tagged same-family different model ships"
else
  bad "tagged same-family different model ships" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# #3062: the tag counts only as the last word of the Verdict line or alone on a line, with or without "Tag:", never inside other text.
tag_case() { # <pr> <ship|refuse> <name> <verdict line suffix> <rest of the comment>
  local n=$1 want=$2 name=$3 h
  mf_pr_add "$n" "feat-tag-$n" "Body"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h" claude/sonnet
  set_checks "$n" "$green_checks"
  gh pr comment "$n" --repo example/repo \
    --body "Verdict: PASS head=$h verifier=ctx_verifier author=ctx_author agent=claude model=opus$4"$'\n'"$5" >/dev/null
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$want" = ship ] && [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n " "$MF_GH_LOG"; then
    ok "$name"
  elif [ "$want" = refuse ] && [ "$SHIP_RC" -ne 0 ] && grep -Fq "same model family" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
    ok "$name"
  else
    bad "$name" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
}
tag_case 30621 refuse "prose that says the Verdict is not tagged refuses" "" \
  $'\nNote: it is not tagged same-family-different-model, because another family is available.'
tag_case 30622 refuse "a Tag: line with more text after the tag refuses" "" $'Tag: same-family-different-model was not used'
tag_case 30623 refuse "a Tag: phrase in the middle of a line refuses" "" $'Note: no Tag: same-family-different-model'
tag_case 30624 ship "the bare tag alone on a line ships" "" $'Command: true\n\n  same-family-different-model \r\nNote: checked.'
tag_case 30627 refuse "a line that starts with the bare tag and goes on refuses" "" $'same-family-different-model was not used'
tag_case 30628 refuse "a sentence that ends with the tag refuses" "" $'Note: not tagged same-family-different-model'
tag_case 30625 ship "the tag at the end of the Verdict line ships" " same-family-different-model" ""
tag_case 30626 ship "a Tag: line below the notes ships" "" $'Command: true\n\nNote: checked.\nTag: same-family-different-model\r'

mf_pr_add 3028 feat-tagged-same "Body"
h3028=$(jq -r .headRefOid "$MF_GH_DIR/pr-3028.json")
mf_self_review 3028 "$h3028" claude/opus
set_checks 3028 "$green_checks"
gh pr comment 3028 --repo example/repo --body "$(printf 'Verdict: PASS head=%s verifier=ctx_verifier author=ctx_author agent=claude model=opus\nTag: same-family-different-model\n' "$h3028")" >/dev/null
run_ship --repo example/repo --pr 3028
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "same agent and model" <<<"$SHIP_OUT"; then
  ok "exact pair still refuses when the Verdict is tagged"
else
  bad "exact pair still refuses when the Verdict is tagged" "rc=$SHIP_RC out=$SHIP_OUT"
fi

mf_pr_add 3031 feat-unchecked $'## Acceptance\n- [ ] still open\n'
h3031=$(jq -r .headRefOid "$MF_GH_DIR/pr-3031.json")
mf_self_review 3031 "$h3031"
set_checks 3031 "$green_checks"
post_verdict 3031 PASS "$h3031"
run_ship --repo example/repo --pr 3031
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "unchecked Acceptance items" <<<"$SHIP_OUT"; then
  ok "unchecked Acceptance refuses"
else
  bad "unchecked Acceptance refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

mf_pr_add 3027 feat-no-self "Body"
h3027=$(jq -r .headRefOid "$MF_GH_DIR/pr-3027.json")
jq --arg l "Builder: agent=cursor model=grok-4.7-high" '.body = $l' "$MF_GH_DIR/pr-3027.json" > "$MF_GH_DIR/pr-3027.tmp" && mv "$MF_GH_DIR/pr-3027.tmp" "$MF_GH_DIR/pr-3027.json"
set_checks 3027 "$green_checks"
post_verdict 3027 PASS "$h3027"
run_ship --repo example/repo --pr 3027
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "PR body needs ## Verification (or ## Self-check)" <<<"$SHIP_OUT"; then
  ok "missing Self-check refuses"
else
  bad "missing Self-check refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# #1882: ship.sh passes the PR diff to pr-body-gate, so a change to a shared function needs a Readers: section.
readers_case() { # <pr> <extra body>; sets SHIP_RC and SHIP_OUT
  local n=$1 h
  mf_pr_add "$n" "feat-readers-$n" "Closes #9"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"
  if [ -n "$2" ]; then
    jq --arg l "$2" '.body = (.body + "\n" + $l + "\n")' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  fi
  set_checks "$n" "$green_checks"
  post_verdict "$n" PASS "$h"
  mkdir -p "$MF_DIR/readers-$n"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "pr diff" ]; then printf %%s "$READERS_DIFF"; exit 0; fi\nexec "%s/gh" "$@"\n' "$MF_BIN" > "$MF_DIR/readers-$n/gh"; chmod +x "$MF_DIR/readers-$n/gh"
  : > "$MF_GH_LOG"
  SHIP_OUT=$(READERS_DIFF=$'diff --git a/lib/shared.py b/lib/shared.py\n--- a/lib/shared.py\n+++ b/lib/shared.py\n@@ -1,2 +1,2 @@ def shared(x):\n-    return x\n+    return x + 1\n' \
    PATH="$MF_DIR/readers-$n:$PATH" bash "$here/ship.sh" --repo example/repo --pr "$n" 2>&1); SHIP_RC=$?
}
readers_case 3033 ""
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Readers:" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a shared function change without Readers: refuses"
else
  bad "a shared function change without Readers: refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi
readers_case 3034 $'Readers:\n- shared: lib/test_shared.py covers its one caller'
if ! grep -Fq "Readers:" <<<"$SHIP_OUT"; then
  ok "a Readers: section naming the changed function passes the body gate"
else
  bad "a Readers: section naming the changed function passes the body gate" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 2070: the Perf: rule reads the --repo target's .agents/head-checks.conf, not the conf of the folder ship runs in.
# This folder's conf asks for docs/, the target's (served by gh, as the origin is not the target) asks for web/.
perf_case() { # <pr> <extra body>; sets SHIP_RC and SHIP_OUT
  local n=$1 h
  mf_pr_add "$n" "feat-perf-$n" "Closes #9" "web/app.ts"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"
  if [ -n "$2" ]; then
    jq --arg l "$2" '.body = (.body + "\n" + $l + "\n")' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  fi
  set_checks "$n" "$green_checks"
  post_verdict "$n" PASS "$h"
  mkdir -p "$MF_DIR/perf-$n" "$MF_GH_DIR/contents/.agents" "$MF_REPO/.agents"
  printf '# perf-paths: web/\n' >"$MF_GH_DIR/contents/.agents/head-checks.conf"
  printf '# perf-paths: docs/\n' >"$MF_REPO/.agents/head-checks.conf"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "pr diff" ]; then printf %%s "$PERF_DIFF"; exit 0; fi\nexec "%s/gh" "$@"\n' "$MF_BIN" >"$MF_DIR/perf-$n/gh"; chmod +x "$MF_DIR/perf-$n/gh"
  : >"$MF_GH_LOG"
  SHIP_OUT=$(PERF_DIFF=$'diff --git a/web/app.ts b/web/app.ts\n--- a/web/app.ts\n+++ b/web/app.ts\n@@ -1 +1 @@\n-a\n+b\n' \
    PATH="$MF_DIR/perf-$n:$PATH" bash "$here/ship.sh" --repo example/repo --pr "$n" 2>&1); SHIP_RC=$?
  rm -f "$MF_REPO/.agents/head-checks.conf"
}
perf_case 3035 ""
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "because the diff touches web/app.ts" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "the target's perf-paths refuse a web/ change without Perf:, though this folder's conf does not name web/"
else
  bad "the target's perf-paths refuse a web/ change without Perf:" "rc=$SHIP_RC out=$SHIP_OUT"
fi
perf_case 3036 $'Perf: n/a: no data reads changed'
if ! grep -Fq "because the diff touches" <<<"$SHIP_OUT"; then
  ok "a Perf: line passes the target's perf path"
else
  bad "a Perf: line passes the target's perf path" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 2079: the fallback fetch of the target's head-checks.conf fails closed. A non-404 error refuses the ship; a 404 is an
# empty conf, so the rule is off and the same web/ change passes the Perf: rule.
conf_fetch_case() { # <pr> <gh error text>; sets SHIP_RC and SHIP_OUT
  local n=$1 h
  mf_pr_add "$n" "feat-conf-$n" "Closes #9" "web/app.ts"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"
  set_checks "$n" "$green_checks"
  post_verdict "$n" PASS "$h"
  mkdir -p "$MF_DIR/conf-$n"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "pr diff" ]; then printf %%s "$CONF_DIFF"; exit 0; fi\nif [ "$1" = api ] && [ "$2" = "repos/example/repo/contents/.agents/head-checks.conf" ]; then echo "gh: $CONF_ERR" >&2; exit 1; fi\nexec "%s/gh" "$@"\n' "$MF_BIN" >"$MF_DIR/conf-$n/gh"; chmod +x "$MF_DIR/conf-$n/gh"
  : >"$MF_GH_LOG"
  SHIP_OUT=$(CONF_ERR="$2" CONF_DIFF=$'diff --git a/web/app.ts b/web/app.ts\n--- a/web/app.ts\n+++ b/web/app.ts\n@@ -1 +1 @@\n-a\n+b\n' \
    PATH="$MF_DIR/conf-$n:$PATH" bash "$here/ship.sh" --repo example/repo --pr "$n" 2>&1); SHIP_RC=$?
}
conf_fetch_case 3037 "HTTP 502"
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "head-checks.conf to check the Perf: rule" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a non-404 error fetching the target's head-checks.conf refuses the ship"
else
  bad "a non-404 error fetching the target's head-checks.conf refuses the ship" "rc=$SHIP_RC out=$SHIP_OUT"
fi
conf_fetch_case 3038 "Not Found (HTTP 404)"
if ! grep -Fq "head-checks.conf" <<<"$SHIP_OUT" && ! grep -Fq "because the diff touches" <<<"$SHIP_OUT"; then
  ok "a 404 for the target's head-checks.conf means no conf, so the Perf: rule is off"
else
  bad "a 404 for the target's head-checks.conf means no conf, so the Perf: rule is off" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 1952: a stacked PR (base is another branch) merges only while an open PR still has that base as its head.
stack_case() { # <pr> <branch> <base branch>; sets SHIP_RC and SHIP_OUT
  local n=$1 b=$2 base=$3 h
  mf_pr_add "$n" "$b" "Body"
  jq --arg base "$base" '.baseRefName = $base' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"; set_checks "$n" "$green_checks"; post_verdict "$n" PASS "$h"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
}
mf_pr_add 3040 feat-base-merged "Body"
jq '.state = "MERGED"' "$MF_GH_DIR/pr-3040.json" > "$MF_GH_DIR/pr-3040.tmp" && mv "$MF_GH_DIR/pr-3040.tmp" "$MF_GH_DIR/pr-3040.json"
stack_case 3041 feat-stacked-merged feat-base-merged
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "base feat-base-merged is merged; retarget to main and rebase" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "stacked PR whose base PR is merged refuses and names the default branch"
else
  bad "stacked PR whose base PR is merged refuses and names the default branch" "rc=$SHIP_RC out=$SHIP_OUT"
fi
mf_pr_add 3042 feat-base-live "Body"
stack_case 3043 feat-stacked-live feat-base-live
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 3043 ]]; then
  ok "stacked PR whose base PR is still open ships"
else
  bad "stacked PR whose base PR is still open ships" "rc=$SHIP_RC out=$SHIP_OUT"
fi
stack_case 3044 feat-default-base main
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 3044 ]]; then
  ok "PR whose base is the default branch ships"
else
  bad "PR whose base is the default branch ships" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 11. Edited FAIL still blocks an older PASS
mf_pr_add 11 feat-edited-fail "Body"
h11=$(jq -r .headRefOid "$MF_GH_DIR/pr-11.json")
set_checks 11 "$green_checks"
post_verdict 11 PASS "$h11"
post_verdict 11 FAIL "$h11"
mf_comment_flag 11 1 edited true
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 11
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -Fq "newest Verdict on PR 11 is FAIL" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "edited FAIL still blocks older PASS"
else
  bad "edited FAIL still blocks older PASS" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 12. Empty statusCheckRollup refuses
mf_pr_add 12 feat-nochecks "Body"
h12=$(jq -r .headRefOid "$MF_GH_DIR/pr-12.json")
set_checks 12 '[]'
post_verdict 12 PASS "$h12"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 12
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -Fq "no checks reported at head $h12" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "empty statusCheckRollup refuses"
else
  bad "empty statusCheckRollup refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 12a. A check name is judged by its newest run; a superseded SKIPPED run does not block
rollup_case() { # <pr> <expect ship|refuse> <label> <json array>
  local n=$1 want=$2 label=$3 h
  mf_pr_add "$n" "feat-rollup-$n" "Body"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); mf_self_review "$n" "$h"
  set_checks "$n" "$4"; post_verdict "$n" PASS "$h"
  run_ship --repo example/repo --pr "$n"
  if [ "$want" = ship ] && [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ $n ]]; then ok "$label"
  elif [ "$want" = refuse ] && [ "$SHIP_RC" -ne 0 ] && grep -Fq "required checks are not all SUCCESS" <<<"$SHIP_OUT"; then ok "$label"
  else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
rollup_case 121 ship "SKIPPED newer than SUCCESS, same name, ships" \
  '[{"name":"head-checks","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-11-14T06:13:43Z","completedAt":"2026-11-14T06:13:43Z"},{"name":"head-checks","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-14T05:36:50Z","completedAt":"2026-11-14T05:52:44Z"},{"context":"review","state":"SUCCESS","startedAt":"2026-11-14T06:12:34Z"}]'
rollup_case 122 refuse "SKIPPED as the only run of a name refuses" \
  '[{"name":"head-checks","status":"COMPLETED","conclusion":"SKIPPED","startedAt":"2026-11-14T06:13:43Z","completedAt":"2026-11-14T06:13:43Z"}]'
rollup_case 123 refuse "newer FAILURE over older SUCCESS refuses" \
  '[{"name":"head-checks","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-14T05:36:50Z","completedAt":"2026-11-14T05:52:44Z"},{"name":"head-checks","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-11-14T06:00:00Z","completedAt":"2026-11-14T06:10:00Z"}]'
rollup_case 124 ship "newer SUCCESS over older FAILURE ships" \
  '[{"name":"head-checks","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-11-14T05:36:50Z","completedAt":"2026-11-14T05:52:44Z"},{"name":"head-checks","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-14T06:00:00Z","completedAt":"2026-11-14T06:10:00Z"}]'
rollup_case 125 refuse "pending newer run over older SUCCESS refuses" \
  '[{"name":"head-checks","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-14T05:36:50Z","completedAt":"2026-11-14T05:52:44Z"},{"name":"head-checks","status":"IN_PROGRESS","conclusion":"","startedAt":"2026-11-14T06:00:00Z"}]'

# 13. No Self-review needed, no builder dispatch required, no cwd root check: the PR lands from any directory.
# The board call stays on the local Orca when the dispatch record names no remote host.
mf_pr_add 13 feat-no-self-review "Body"
h13=$(jq -r .headRefOid "$MF_GH_DIR/pr-13.json")
mf_self_review 13 "$h13"
set_checks 13 "$green_checks"
post_verdict 13 PASS "$h13" ctx_never_seen ctx_unknown_author
: > "$MF_GH_LOG"
rm -f "$MF_DIR/orca-called"
printf '%s\n' '{"ok":true,"result":{"worktrees":[{"path":"/wt/issue-13","branch":"refs/heads/feat-no-self-review"},{"path":"/wt/other","branch":"refs/heads/other"}]}}' > "$MF_DIR/orca-list"
SHIP_OUT=$(cd "$MF_REPO" && bash "$here/ship.sh" --repo example/repo --pr 13 2>&1); SHIP_RC=$?
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 13 ]] \
  && grep -Fxq 'worktree set --worktree path:/wt/issue-13 --workspace-status completed' "$MF_DIR/orca-called" \
  && ! grep -q 'branch:' "$MF_DIR/orca-called" && ! grep -q '/wt/other' "$MF_DIR/orca-called" \
  && ! grep -q -- '--environment' "$MF_DIR/orca-called" \
  && ! grep -q 'worker-list' "$MF_DIR/orca-called" \
  && ! grep -q "Self-review" <<<"$(jq -r .body "$MF_GH_DIR/pr-13.json")"; then
  ok "no Self-review check; sets the merged branch's worktree completed by path on the local Orca"
else
  bad "no Self-review check; sets the merged branch's worktree completed by path on the local Orca" "rc=$SHIP_RC out=$SHIP_OUT called=$(cat "$MF_DIR/orca-called" 2>/dev/null)"
fi

# 13a. A failing board call warns and does not undo or fail the merge
mf_pr_add 133 feat-board-fails "Body"
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-133.json"); mf_self_review 133 "$h"; set_checks 133 "$green_checks"
post_verdict 133 PASS "$h"
printf '%s\n' '{"ok":true,"result":{"worktrees":[{"path":"/wt/feat-board-fails","branch":"refs/heads/feat-board-fails"}]}}' > "$MF_DIR/orca-list"
SHIP_OUT=$(ORCA_FAKE_RC=1 bash "$here/ship.sh" --repo example/repo --pr 133 2>&1); SHIP_RC=$?
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 133 ]] && grep -Fq "could not set completed on path:/wt/feat-board-fails" <<<"$SHIP_OUT"; then
  ok "board failure after merge only warns"
else
  bad "board failure after merge only warns" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# 988. The worktree is on another host. A local set answers selector_not_found; the dispatch record names the host.
mf_pr_add 988 feat-988 "Body"
h988=$(jq -r .headRefOid "$MF_GH_DIR/pr-988.json")
mf_self_review 988 "$h988"
set_checks 988 "$green_checks"
post_verdict 988 PASS "$h988"
cat > "$MF_DIR/fake-orca-988" <<'EOS'
#!/usr/bin/env bash
echo "$*" >> "$ORCA_LOG"
case "$*" in
  orchestration\ worker-list\ *)
    printf '%s\n' '{"ok":true,"result":{"workers":[{"host":"blueDevil","projection":{"host":{"id":"blueDevil"}},"workspace":"repo::/remote/feat-988"}]}}'
    ;;
  'worktree list --json')
    printf '%s\n' '{"ok":true,"result":{"truncated":false,"worktrees":[]}}'
    ;;
  'worktree list --environment blueDevil --json')
    printf '%s\n' '{"ok":true,"result":{"truncated":false,"worktrees":[{"path":"/remote/feat-988","branch":"refs/heads/feat-988"}]}}'
    ;;
  *'--environment blueDevil'*)
    exit 0
    ;;
  'worktree set '*)
    echo 'selector_not_found' >&2
    exit 1
    ;;
  *) echo "unexpected orca: $*" >&2; exit 1 ;;
esac
EOS
chmod +x "$MF_DIR/fake-orca-988"
: > "$MF_DIR/orca-called"
SHIP_OUT=$(ORCA_LOG="$MF_DIR/orca-called" ORCA_CLI_COMMAND="$MF_DIR/fake-orca-988" bash "$here/ship.sh" --repo example/repo --pr 988 2>&1); SHIP_RC=$?
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 988 ]] \
  && grep -Fxq 'worktree set --worktree path:/remote/feat-988 --workspace-status completed --environment blueDevil' "$MF_DIR/orca-called" \
  && ! grep -Fq 'selector_not_found' <<<"$SHIP_OUT"; then
  ok "board status is set on the host from the dispatch record"
else
  bad "board status is set on the host from the dispatch record" "rc=$SHIP_RC out=$SHIP_OUT called=$(cat "$MF_DIR/orca-called" 2>/dev/null)"
fi

# --environment skips the lookup and is the host the card is set on.
mf_pr_add 989 feat-989 "Body"
h989=$(jq -r .headRefOid "$MF_GH_DIR/pr-989.json")
mf_self_review 989 "$h989"
set_checks 989 "$green_checks"
post_verdict 989 PASS "$h989"
printf '%s\n' '{"ok":true,"result":{"worktrees":[{"path":"/wt/feat-989","branch":"refs/heads/feat-989"}]}}' > "$MF_DIR/orca-list"
: > "$MF_DIR/orca-called"
SHIP_OUT=$(bash "$here/ship.sh" --repo example/repo --pr 989 --environment other-host 2>&1); SHIP_RC=$?
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 989 ]] \
  && [ "$(cat "$MF_DIR/orca-called")" = "worktree list --environment other-host --json
worktree set --worktree path:/wt/feat-989 --workspace-status completed --environment other-host" ]; then
  ok "--environment sets the card on that host without a lookup"
else
  bad "--environment sets the card on that host without a lookup" "rc=$SHIP_RC out=$SHIP_OUT called=$(cat "$MF_DIR/orca-called" 2>/dev/null)"
fi

# 1184. Every worktree of the issue is completed: builder, verify, rework and their -2..-n copies. Others stay.
mf_pr_add 1184 feat-1184 "Closes #4242"
h1184=$(jq -r .headRefOid "$MF_GH_DIR/pr-1184.json")
mf_self_review 1184 "$h1184"
set_checks 1184 "$green_checks"
post_verdict 1184 PASS "$h1184"
printf '%s\n' '{"ok":true,"result":{"worktrees":[
 {"path":"/wt/issue-4242","branch":"refs/heads/feat-1184"},
 {"path":"/wt/issue-4242-2","branch":"refs/heads/feat-1184-2"},
 {"path":"/wt/verify-4242","branch":"refs/heads/verify-x"},
 {"path":"/wt/verify-4242-3","branch":""},
 {"path":"/wt/rework-4242-2","branch":"refs/heads/rework-y"},
 {"path":"/wt/verify-42420","branch":"refs/heads/z"},
 {"path":"/wt/verify-9999","branch":"refs/heads/w"}]}}' > "$MF_DIR/orca-list"
: > "$MF_DIR/orca-called"
SHIP_OUT=$(bash "$here/ship.sh" --repo example/repo --pr 1184 2>&1); SHIP_RC=$?
done_paths=$(grep -o 'path:[^ ]*' "$MF_DIR/orca-called" | sort | tr '\n' ' ')
if [ "$SHIP_RC" -eq 0 ] \
  && [ "$done_paths" = "path:/wt/issue-4242 path:/wt/issue-4242-2 path:/wt/rework-4242-2 path:/wt/verify-4242 path:/wt/verify-4242-3 " ]; then
  ok "ship completes the builder, verify and rework worktrees of the issue, copies included"
else
  bad "ship completes the builder, verify and rework worktrees of the issue, copies included" "rc=$SHIP_RC paths=$done_paths out=$SHIP_OUT"
fi
rm -f "$MF_DIR/orca-list"

# 13b. A Verdict without agent and model refuses; a PR without a Builder line refuses
mf_pr_add 131 feat-old-verdict "Body"
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-131.json"); mf_self_review 131 "$h"; set_checks 131 "$green_checks"
post_verdict 131 PASS "$h" ctx_verifier ctx_author none
run_ship --repo example/repo --pr 131
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "does not record the verifier agent and model" <<<"$SHIP_OUT"; then ok "Verdict without agent and model refuses"; else bad "Verdict without agent and model refuses" "rc=$SHIP_RC out=$SHIP_OUT"; fi
mf_pr_add 132 feat-no-builder "Body"
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-132.json"); set_checks 132 "$green_checks"; post_verdict 132 PASS "$h"
run_ship --repo example/repo --pr 132
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "no 'Builder: agent=<agent> model=<model>' line" <<<"$SHIP_OUT"; then ok "PR without a Builder line refuses"; else bad "PR without a Builder line refuses" "rc=$SHIP_RC out=$SHIP_OUT"; fi
# A verifier from a different model family passes the pair rule.
mf_pr_add 133 feat-other-agent "Body"
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-133.json"); mf_self_review 133 "$h" claude/opus; set_checks 133 "$green_checks"; post_verdict 133 PASS "$h" ctx_verifier ctx_author antigravity/gemini-3-pro
run_ship --repo example/repo --pr 133
if [ "$SHIP_RC" -eq 0 ]; then ok "a verifier from a different model family passes"; else bad "a verifier from a different model family passes" "rc=$SHIP_RC out=$SHIP_OUT"; fi

# 13c. Docs only: a cold Review: PASS at the head (or a Verdict, see 13d) lands; code still needs a Verdict
docs_case() { # <pr> <branch> <file> <review line or empty> <expect ship|refuse> <label> [text] [flags]
  local n=$1 b=$2 f=$3 line=$4 expect=$5 label=$6 text=${7:-} h
  mf_pr_add "$n" "$b" "Body" "$f"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); set_checks "$n" "$green_checks"
  [ -z "$line" ] || gh pr comment "$n" --repo example/repo --body "${line//@HEAD@/$h}" >/dev/null
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
docs_case 134 feat-docs-pass notes/doc.md "Review: PASS head=@HEAD@ model=opus" ship "docs only PR lands on a cold Review: PASS"
docs_case 135 feat-docs-frag changelog.d/135-x.md "Review: PASS head=@HEAD@ main=$(printf 'b%.0s' {1..40}) model=opus" ship "changelog fragment PR lands on Review: PASS with a main= tail"
docs_case 136 feat-docs-none notes/doc2.md "" refuse "docs only PR without Review refuses" "needs a cold 'Review: PASS head="
docs_case 137 feat-docs-stale notes/doc3.md "Review: PASS head=$(printf 'c%.0s' {1..40})" refuse "Review at another head refuses" "needs a cold 'Review: PASS head="
docs_case 138 feat-code-review-only notes/code.sh "Review: PASS head=@HEAD@" refuse "a code PR does not land on Review: PASS" "missing Verdict comment"
mf_pr_add 139 feat-docs-fail "Body" notes/doc4.md
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-139.json"); set_checks 139 "$green_checks"
gh pr comment 139 --repo example/repo --body "Review: PASS head=$h" >/dev/null; gh pr comment 139 --repo example/repo --body "Review: FAIL head=$h" >/dev/null
run_ship --repo example/repo --pr 139
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "newest Review on PR 139 is FAIL" <<<"$SHIP_OUT"; then ok "a newer Review: FAIL refuses a docs only PR"; else bad "a newer Review: FAIL refuses a docs only PR" "rc=$SHIP_RC out=$SHIP_OUT"; fi
mf_pr_add 140 feat-docs-edited "Body" notes/doc5.md
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-140.json"); set_checks 140 "$green_checks"
gh pr comment 140 --repo example/repo --body "Review: PASS head=$h" >/dev/null; mf_comment_flag 140 0 edited true
run_ship --repo example/repo --pr 140
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "needs a cold 'Review: PASS head=" <<<"$SHIP_OUT"; then ok "an edited Review: PASS does not count"; else bad "an edited Review: PASS does not count" "rc=$SHIP_RC out=$SHIP_OUT"; fi

# 13d. Docs only: a post-verdict.sh Verdict at the exact head also lands; FAIL or an older head refuses
docs_verdict_case() { # <pr> <branch> <file> <result> <verdict head: @HEAD@ or sha> <expect ship|refuse> <label> [text]
  local n=$1 b=$2 f=$3 res=$4 vh=$5 expect=$6 label=$7 text=${8:-} h
  mf_pr_add "$n" "$b" "Body" "$f"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); mf_self_review "$n" "$h" cursor/grok-4.7-high; set_checks "$n" "$green_checks"
  post_verdict "$n" "$res" "${vh//@HEAD@/$h}"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
docs_verdict_case 141 feat-docs-vpass notes/v1.md PASS @HEAD@ ship "docs only PR lands on a Verdict: PASS at the head"
docs_verdict_case 142 feat-docs-vnotes notes/v2.md PASS+NOTES @HEAD@ ship "docs only PR lands on a Verdict: PASS+NOTES at the head"
docs_verdict_case 143 feat-docs-vold notes/v3.md PASS "$(printf 'c%.0s' {1..40})" refuse "a Verdict at an older head does not count" "needs a cold 'Review: PASS head="
docs_verdict_case 144 feat-docs-vfail notes/v4.md FAIL @HEAD@ refuse "a FAIL Verdict at the head refuses a docs only PR" "newest Verdict on PR 144 is FAIL"
mf_pr_add 145 feat-docs-vsame "Body" notes/v5.md
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-145.json"); mf_self_review 145 "$h" claude/opus; set_checks 145 "$green_checks"; post_verdict 145 PASS "$h"
run_ship --repo example/repo --pr 145
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "is the same agent and model as the builder" <<<"$SHIP_OUT"; then ok "a docs Verdict from the builder's own agent and model refuses"; else bad "a docs Verdict from the builder's own agent and model refuses" "rc=$SHIP_RC out=$SHIP_OUT"; fi

# 13e. Tier 0 (#1730): test files and docs only, 150 changed lines or fewer, take the docs lane (cold Review: PASS, no Verdict)
docs_case 1730 feat-t0-pass script/tests/test_t0.py "Review: PASS head=@HEAD@ model=opus" ship "tier 0 test only PR lands on a cold Review: PASS and green Checks"
docs_case 1731 feat-t0-none script/tests/test_t0b.py "" refuse "tier 0 PR without Review refuses" "needs a cold 'Review: PASS head="
docs_case 1732 feat-t0-helper script/tests/lib/t0.sh "Review: PASS head=@HEAD@" refuse "a shared test helper is not tier 0 and needs a Verdict" "missing Verdict comment"
docs_case 1733 feat-t0-auth script/tests/test_auth.py "Review: PASS head=@HEAD@" refuse "a protected path (auth) is not tier 0" "missing Verdict comment"
mf_pr_add 1734 feat-t0-big "Body" script/tests/test_big.py
jq '.files[0].additions = 151' "$MF_GH_DIR/pr-1734.json" > "$MF_GH_DIR/pr-1734.tmp" && mv "$MF_GH_DIR/pr-1734.tmp" "$MF_GH_DIR/pr-1734.json"
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-1734.json"); set_checks 1734 "$green_checks"; gh pr comment 1734 --repo example/repo --body "Review: PASS head=$h" >/dev/null
run_ship --repo example/repo --pr 1734
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT"; then ok "a test only PR over 150 lines is not tier 0"; else bad "a test only PR over 150 lines is not tier 0" "rc=$SHIP_RC out=$SHIP_OUT"; fi
mf_pr_add 1735 feat-t0-red "Body" script/tests/test_red.py
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-1735.json"); gh pr comment 1735 --repo example/repo --body "Review: PASS head=$h" >/dev/null
run_ship --repo example/repo --pr 1735
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "checks" <<<"$SHIP_OUT"; then ok "tier 0 still needs green Checks at the head"; else bad "tier 0 still needs green Checks at the head" "rc=$SHIP_RC out=$SHIP_OUT"; fi

# 13f. Review: PASS with model=none (or no model) is not a cold review: the docs lane falls through to a Verdict at the head (#1730 follow-up)
review_none_case() { # <pr> <branch> <file> <Verdict result or none> <review line> <expect ship|refuse> <label> [text]
  local n=$1 b=$2 f=$3 res=$4 line=$5 expect=$6 label=$7 text=${8:-} h
  mf_pr_add "$n" "$b" "Body" "$f"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); mf_self_review "$n" "$h" cursor/grok-4.7-high; set_checks "$n" "$green_checks"
  gh pr comment "$n" --repo example/repo --body "${line//@HEAD@/$h}" >/dev/null
  [ "$res" = none ] || post_verdict "$n" "$res" "$h"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
review_none_case 1740 feat-none-only notes/n1.md none "Review: PASS head=@HEAD@ model=none" refuse "a docs PR with Review: PASS model=none and no Verdict refuses" "no Verdict: PASS found"
review_none_case 1741 feat-none-pass notes/n2.md PASS "Review: PASS head=@HEAD@ model=none" ship "a docs PR with Review: PASS model=none lands on a Verdict: PASS"
review_none_case 1742 feat-none-notes notes/n3.md PASS+NOTES "Review: PASS head=@HEAD@ model=none" ship "a docs PR with Review: PASS model=none lands on a Verdict: PASS+NOTES"
review_none_case 1743 feat-none-real notes/n4.md none "Review: PASS head=@HEAD@ model=opus" ship "a docs PR with a real-model Review: PASS lands without a Verdict"
review_none_case 1744 feat-none-nomodel notes/n5.md none "Review: PASS head=@HEAD@" refuse "a docs PR with Review: PASS and no model refuses without a Verdict" "no Verdict: PASS found"
review_none_case 1745 feat-none-tier0 script/tests/test_none.py none "Review: PASS head=@HEAD@ model=none" refuse "a tier 0 code-and-test PR with Review: PASS model=none and no Verdict refuses" "no Verdict: PASS found"
# Masking: an edited or minimized later comment cannot hide an earlier unedited FAIL at the head
mf_pr_add 1746 feat-mask-vfail "Body" notes/m1.md
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-1746.json"); mf_self_review 1746 "$h" cursor/grok-4.7-high; set_checks 1746 "$green_checks"
gh pr comment 1746 --repo example/repo --body "Review: PASS head=$h model=none" >/dev/null
post_verdict 1746 FAIL "$h"; post_verdict 1746 PASS "$h"; mf_comment_flag 1746 2 edited true
run_ship --repo example/repo --pr 1746
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "newest Verdict on PR 1746 is FAIL" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "an edited Verdict: PASS does not hide an earlier unedited Verdict: FAIL"; else bad "an edited Verdict: PASS does not hide an earlier unedited Verdict: FAIL" "rc=$SHIP_RC out=$SHIP_OUT"; fi
mf_pr_add 1747 feat-mask-minimized "Body" notes/m2.md
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-1747.json"); mf_self_review 1747 "$h" cursor/grok-4.7-high; set_checks 1747 "$green_checks"
gh pr comment 1747 --repo example/repo --body "Review: PASS head=$h model=none" >/dev/null
post_verdict 1747 FAIL "$h"; post_verdict 1747 PASS "$h"; mf_comment_flag 1747 2 minimized true
run_ship --repo example/repo --pr 1747
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "newest Verdict on PR 1747 is FAIL" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "a minimized Verdict: PASS does not hide an earlier unedited Verdict: FAIL"; else bad "a minimized Verdict: PASS does not hide an earlier unedited Verdict: FAIL" "rc=$SHIP_RC out=$SHIP_OUT"; fi
mf_pr_add 1748 feat-mask-review "Body" notes/m3.md
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-1748.json"); set_checks 1748 "$green_checks"
gh pr comment 1748 --repo example/repo --body "Review: FAIL head=$h model=opus" >/dev/null; gh pr comment 1748 --repo example/repo --body "Review: PASS head=$h model=opus" >/dev/null; mf_comment_flag 1748 1 edited true
run_ship --repo example/repo --pr 1748
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "newest Review on PR 1748 is FAIL" <<<"$SHIP_OUT"; then ok "an edited Review: PASS does not hide an earlier unedited Review: FAIL"; else bad "an edited Review: PASS does not hide an earlier unedited Review: FAIL" "rc=$SHIP_RC out=$SHIP_OUT"; fi

# 13g. size:S (#2259): a code PR whose closing issues are all size:S lands on a cold Review: PASS and green Checks, no Verdict.
# Same size rules as fleet-watch pr_budget_size: the largest closing issue decides, no closing issue is M, unreadable is not S.
for n in 22590 22591 22592; do echo 'no secops line' > "$so_dir/issue-$n.txt"; done
echo size:S > "$so_dir/issue-22590.labels"; printf 'P2\nready-for-agent\n' > "$so_dir/issue-22591.labels"; echo size:L > "$so_dir/issue-22592.labels"
size_case() { # <pr> <body> <file> <review line or empty> <Verdict result or none> <expect ship|refuse> <label> [text]
  local n=$1 body=$2 f=$3 line=$4 res=$5 expect=$6 label=$7 text=${8:-} h
  mf_pr_add "$n" "feat-size-$n" "$body" "$f"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); mf_self_review "$n" "$h" cursor/grok-4.7-high; set_checks "$n" "$green_checks"
  [ -z "$line" ] || gh pr comment "$n" --repo example/repo --body "${line//@HEAD@/$h}" >/dev/null
  [ "$res" = none ] || post_verdict "$n" "$res" "$h"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG" && grep -q 'size:S (#2259)' <<<"$SHIP_OUT"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
size_case 22601 "Closes #22590" notes/s1.sh "Review: PASS head=@HEAD@ model=opus" none ship "a size:S code PR lands on a cold Review: PASS and green Checks with no Verdict"
size_case 22602 "Closes #22590" notes/s2.sh "Review: PASS head=@HEAD@ model=none" none refuse "a size:S PR with Review: PASS model=none and no Verdict refuses" "size:S PR 22602 needs a cold 'Review: PASS head="
size_case 22603 "Closes #22590" notes/s3.sh "" none refuse "a size:S PR with no Review refuses" "size:S PR 22603 needs a cold 'Review: PASS head="
size_case 22604 "Closes #22591" notes/s4.sh "Review: PASS head=@HEAD@ model=opus" none refuse "a size:M PR (no size label) with no Verdict refuses" "missing Verdict comment"
size_case 22605 "Closes #22592" notes/s5.sh "Review: PASS head=@HEAD@ model=opus" none refuse "a size:L PR with no Verdict refuses" "missing Verdict comment"
size_case 22606 $'Closes #22590\nCloses #22591' notes/s6.sh "Review: PASS head=@HEAD@ model=opus" none refuse "a PR closing a size:S and a size:M issue is M and needs a Verdict" "missing Verdict comment"
size_case 22607 "Body" notes/s7.sh "Review: PASS head=@HEAD@ model=opus" none refuse "a PR closing no issue is M and needs a Verdict" "missing Verdict comment"
size_case 22608 "Closes #22599" notes/s8.sh "Review: PASS head=@HEAD@ model=opus" none refuse "a PR whose closing issue cannot be read is not S and needs a Verdict" "missing Verdict comment"
size_case 22609 "Closes #22590" notes/s9.sh "Review: PASS head=@HEAD@ model=opus" FAIL refuse "a size:S PR with a Verdict: FAIL at the head refuses" "newest Verdict on PR 22609 is FAIL"
size_case 22610 "Closes #22590" .claude/hooks/size-s.py "Review: PASS head=@HEAD@ model=opus" none refuse "a size:S PR on a protected path still waits for the owner" "waits for the owner"
mf_pr_add 22611 feat-size-22611 "Closes #22590" notes/s11.sh
h=$(jq -r .headRefOid "$MF_GH_DIR/pr-22611.json"); set_checks 22611 "$green_checks"
gh pr comment 22611 --repo example/repo --body "Review: PASS head=$h model=opus" >/dev/null; gh pr comment 22611 --repo example/repo --body "Review: FAIL head=$h model=opus" >/dev/null
: > "$MF_GH_LOG"; run_ship --repo example/repo --pr 22611
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "newest Review on PR 22611 is FAIL" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "a size:S PR with a newer Review: FAIL refuses"; else bad "a size:S PR with a newer Review: FAIL refuses" "rc=$SHIP_RC out=$SHIP_OUT"; fi

# 14-15. Patch-id carry refuses an empty or whitespace-only commit after the verdict head (#771)
blank_case() { # <pr> <branch> <empty|whitespace>
  local n=$1 b=$2 kind=$3 old new
  mf_pr_add "$n" "$b" "Body"
  old=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  "$MF_REAL_GIT" -C "$MF_REPO" checkout -q "$b"
  if [ "$kind" = empty ]; then
    "$MF_REAL_GIT" -C "$MF_REPO" commit -q --allow-empty -m "empty"
  else
    printf '%s   \n' "$b" > "$MF_REPO/$b.txt"
    "$MF_REAL_GIT" -C "$MF_REPO" commit -q -am "whitespace"
  fi
  "$MF_REAL_GIT" -C "$MF_REPO" push -q -f origin "$b"
  "$MF_REAL_GIT" -C "$MF_REPO" checkout -q main
  new=$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse "$b")
  jq --arg h "$new" '.headRefOid = $h' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  mf_self_review "$n" "$new"
  set_checks "$n" "$green_checks"
  post_verdict "$n" PASS "$old"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$SHIP_RC" -ne 0 ] && grep -Fq "commit ${new:0:12} after verdict head ${old:0:12} is empty or whitespace only" <<<"$SHIP_OUT" \
    && ! grep -q "pr merge" "$MF_GH_LOG"; then
    ok "$kind commit after verdict head refuses"
  else
    bad "$kind commit after verdict head refuses" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
}
blank_case 14 feat-empty empty
blank_case 15 feat-ws whitespace

# 940. A wording-only change after the Verdict head ships on green checks; code, protected paths and code fences keep the patch-id refusal
wording_case() { # <pr> <branch> <file> <content> <expect ship|refuse> <label> [rename-from: a file the PR already has, moved to <file> unchanged] [pre: content <file> has at the Verdict head]
  local n=$1 b=$2 f=$3 content=$4 expect=$5 label=$6 from=${7:-} pre=${8:-} old new
  mf_pr_add "$n" "$b" "Body" ${from:+"$from"}
  if [ -n "$pre" ]; then
    "$MF_REAL_GIT" -C "$MF_REPO" checkout -q "$b"
    mkdir -p "$MF_REPO/$(dirname "$f")"
    printf '%s\n' "$pre" > "$MF_REPO/$f"
    "$MF_REAL_GIT" -C "$MF_REPO" add -A
    "$MF_REAL_GIT" -C "$MF_REPO" commit -q -m "before verdict"
    "$MF_REAL_GIT" -C "$MF_REPO" push -q -f origin "$b"
    "$MF_REAL_GIT" -C "$MF_REPO" checkout -q main
    jq --arg h "$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse "$b")" '.headRefOid = $h' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  fi
  old=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  "$MF_REAL_GIT" -C "$MF_REPO" checkout -q "$b"
  mkdir -p "$MF_REPO/$(dirname "$f")"
  if [ -n "$from" ]; then
    "$MF_REAL_GIT" -C "$MF_REPO" mv "$from" "$f"
  else
    printf '%s\n' "$content" > "$MF_REPO/$f"
  fi
  "$MF_REAL_GIT" -C "$MF_REPO" add -A
  "$MF_REAL_GIT" -C "$MF_REPO" commit -q -m "after verdict"
  "$MF_REAL_GIT" -C "$MF_REPO" push -q -f origin "$b"
  "$MF_REAL_GIT" -C "$MF_REPO" checkout -q main
  new=$("$MF_REAL_GIT" -C "$MF_REPO" rev-parse "$b")
  jq --arg h "$new" --arg f "$f" '.headRefOid = $h | .files += [{path:$f, filename:$f}]' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  mf_self_review "$n" "$new"
  set_checks "$n" "$green_checks"
  post_verdict "$n" PASS "$old"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "patch-id does not match" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
wording_case 60 feat-word-docs docs/note.md "plain words" ship "docs text change after the Verdict ships with no new Verdict"
wording_case 61 feat-word-log changelog.d/61-x.md "a fragment" ship "changelog fragment after the Verdict ships"
wording_case 62 feat-word-top README.md "top level words" ship "top level .md after the Verdict ships"
wording_case 63 feat-word-sh script/new.sh "echo hi" refuse "a .sh change after the Verdict is refused"
wording_case 64 feat-word-hook .claude/hooks/guard.md "words" refuse "a hooks path change after the Verdict is refused"
wording_case 65 feat-word-intent docs/intent/x.md "words" refuse "an intent change after the Verdict is refused"
wording_case 66 feat-word-fence docs/fence.md '```sh
rm -rf x
```' refuse "a docs change that adds a code fence is refused"
wording_case 67 feat-word-nested notes/other.md "words" refuse "a .md outside docs and changelog.d is refused"
wording_case 68 feat-word-rename docs/run.md "" refuse "a script renamed into docs after the Verdict is refused" script/run.sh
fence_doc='intro
```sh
rm -rf x
```
outro'
wording_case 69 feat-word-infence docs/f1.md 'intro
```sh
rm -rf y
```
outro' refuse "an edit to a line inside an existing code fence is refused" "" "$fence_doc"
wording_case 70 feat-word-outfence docs/f2.md 'intro changed
```sh
rm -rf x
```
outro' ship "a prose edit outside an existing code fence still ships" "" "$fence_doc"
wording_case 71 feat-word-claude CLAUDE.md "@AGENTS.md" refuse "a top level CLAUDE.md change is refused"

# --mechanical: pure substitution or deletion lands with no Verdict, on a cold Review: PASS at the head (#2971)
mech_case() { # <pr> <expect ship|refuse> <label> <text> <diff body> [file] [Review line, default a PASS at @HEAD@; "none" posts none] [PR body]; the fake gh serves a PR diff of the file list, so fixtures use a wrapper
  local n=$1 expect=$2 label=$3 text=$4 diff=$5 review=${7:-Review: PASS head=@HEAD@ model=opus} h
  mf_pr_add "$n" "feat-mech-$n" "${8:-Body}" "${6:-script/mech-$n.sh}"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); set_checks "$n" "$green_checks"
  [ "$review" = none ] || gh pr comment "$n" --repo example/repo --body "${review//@HEAD@/$h}" >/dev/null
  [ -z "${MECH_EDITED:-}" ] || mf_comment_flag "$n" 0 edited true
  mkdir -p "$MF_DIR/mech-$n"
  printf '#!/usr/bin/env bash\nif [ "$1 $2" = "pr diff" ]; then printf %%s "$MECH_DIFF"; exit 0; fi\nexec "%s/bin/gh" "$@"\n' "$so_dir" > "$MF_DIR/mech-$n/gh"; chmod +x "$MF_DIR/mech-$n/gh"
  : > "$MF_GH_LOG"
  SHIP_OUT=$(MECH_DIFF="$diff" PATH="$MF_DIR/mech-$n:$PATH" bash "$here/ship.sh" --repo example/repo --pr "$n" --mechanical 2>&1); SHIP_RC=$?
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG" && grep -Fq "mechanical lane" <<<"$SHIP_OUT"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
SUBST=$'diff --git a/script/foo.sh b/script/foo.sh\n--- a/script/foo.sh\n+++ b/script/foo.sh\n@@ -1 +1 @@\n-echo old\n+echo new\n'
mech_case 150 ship "mechanical substitution lands on a cold Review: PASS with no Verdict" "" "$SUBST"
mech_case 151 ship "mechanical allows whole file deletion on a cold Review: PASS" "" "$SUBST"$'diff --git a/old.txt b/old.txt\ndeleted file mode 100644\n--- a/old.txt\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-a\n-b\n'
mech_case 152 refuse "mechanical refuses an added logic line" "pure substitution" $'diff --git a/script/foo.sh b/script/foo.sh\n--- a/script/foo.sh\n+++ b/script/foo.sh\n@@ -1 +1,2 @@\n echo hi\n+rm -rf "$x"\n'
mech_case 153 refuse "mechanical names a path with spaces" 'script/a b/c.sh: 0 removed, 1 added' $'diff --git a/script/a b/c.sh b/script/a b/c.sh\n--- a/script/a b/c.sh\n+++ b/script/a b/c.sh\n@@ -1 +1,2 @@\n echo hi\n+rm -rf "$x"\n'
mech_case 154 refuse "mechanical refuses a new script" "new file" $'diff --git a/script/new.sh b/script/new.sh\nnew file mode 100755\n--- /dev/null\n+++ b/script/new.sh\n@@ -0,0 +1 @@\n+echo hi\n'
mech_case 155 refuse "mechanical refuses a rename" "renames" $'diff --git a/a b/b\nsimilarity index 90%\nrename from a\nrename to b\n'
mech_case 156 refuse "mechanical still refuses protected paths" "owner through Elon" "$SUBST" .claude/settings.json
mech_case 157 refuse "mechanical gate file still needs countersign" "Countersign" "$SUBST" script/ship.sh
# #2971: no cold Review: PASS at the exact head, no merge.
no_review="needs a cold 'Review: PASS head="
mech_case 1500 refuse "mechanical substitution with no Review refuses" "$no_review" "$SUBST" "" none
mech_case 1510 refuse "mechanical whole file deletion with no Review refuses" "$no_review" "$SUBST"$'diff --git a/old.txt b/old.txt\ndeleted file mode 100644\n--- a/old.txt\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-a\n-b\n' "" none
mech_case 1501 refuse "mechanical refuses Review: PASS model=none" "$no_review" "$SUBST" "" "Review: PASS head=@HEAD@ model=none"
mech_case 1506 refuse "mechanical refuses a CRLF Review: PASS model=none" "$no_review" "$SUBST" "" $'Review: PASS head=@HEAD@ model=none\r\nbody'
mech_case 1502 refuse "mechanical refuses a Review: PASS with no model" "$no_review" "$SUBST" "" "Review: PASS head=@HEAD@"
mech_case 1503 refuse "mechanical refuses a Review: PASS at another head" "$no_review" "$SUBST" "" "Review: PASS head=dddddddddddddddddddddddddddddddddddddddd model=opus"
mech_case 1504 refuse "mechanical refuses a Review: FAIL at the head" "(found: FAIL)" "$SUBST" "" "Review: FAIL head=@HEAD@ model=opus"
MECH_EDITED=1 mech_case 1505 refuse "mechanical refuses an edited Review: PASS" "$no_review" "$SUBST"
# Template copies of owner only paths are gated too (issue #954)
mech_case 159 refuse "template hook copy waits for the owner" "owner through Elon" "$SUBST" templates/agent-team/.claude/hooks/guard-bash.py
mech_case 160 refuse "template settings copy waits for the owner" "owner through Elon" "$SUBST" templates/agent-team/.claude/settings.json
# Without the flag the same PR needs a Verdict
mf_pr_add 158 feat-mech-noflag "Body" script/mech-158.sh; set_checks 158 "$green_checks"
run_ship --repo example/repo --pr 158
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT"; then ok "without --mechanical the substitution needs a Verdict"; else bad "without --mechanical the substitution needs a Verdict" "rc=$SHIP_RC out=$SHIP_OUT"; fi
run_ship --repo example/repo --pr 158 --mechanical --verdict-from x/dotfiles#1
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "exclusive" <<<"$SHIP_OUT"; then ok "--verdict-from and --mechanical are exclusive"; else bad "--verdict-from and --mechanical are exclusive" "rc=$SHIP_RC out=$SHIP_OUT"; fi

# 13h. dotfiles size:M lane: no protected path, Review PASS and green Checks at the head, no qa Verdict. Any other repo,
# a protected path or a size:L issue still needs the Verdict.
echo size:M > "$so_dir/issue-22700.labels"; echo 'no secops line' > "$so_dir/issue-22700.txt"
dm_case() { # <pr> <repo> <body> <file> <Verdict result or none> <expect ship|refuse> <label> [text]
  local n=$1 r=$2 body=$3 f=$4 res=$5 expect=$6 label=$7 text=${8:-} h
  mf_pr_add "$n" "feat-dm-$n" "$body" "$f"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); mf_self_review "$n" "$h" cursor/grok-4.7-high; set_checks "$n" "$green_checks"
  gh pr comment "$n" --repo example/repo --body "Review: PASS head=$h model=opus" >/dev/null
  [ "$res" = none ] || post_verdict "$n" "$res" "$h"
  : > "$MF_GH_LOG"
  run_ship --repo "$r" --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG" && grep -q 'dotfiles size:M' <<<"$SHIP_OUT"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
dm_case 22701 example/dotfiles "Closes #22700" notes/m1.sh none ship "a non-protected dotfiles size:M PR merges on Review PASS and green Checks with no Verdict"
dm_case 22702 example/dotfiles "Closes #22700" script/ship.sh none refuse "a dotfiles size:M PR touching ship.sh still needs a qa Verdict" "missing Verdict comment"
dm_case 22703 example/dotfiles "Closes #22700" templates/agent-team/.claude/hooks/x.py none refuse "a dotfiles size:M PR touching .claude/hooks still needs a qa Verdict" "missing Verdict comment"
dm_case 22709 example/dotfiles "Closes #22700" templates/agent-team/bin/x.sh none refuse "a dotfiles size:M PR under templates/agent-team still needs a qa Verdict (downstream sync reads it)" "missing Verdict comment"
dm_case 22710 example/dotfiles "Closes #22700" script/agent-hooks/guard.sh none refuse "a dotfiles size:M PR on script/agent-hooks/guard.sh still needs a qa Verdict" "missing Verdict comment"
dm_case 22704 example/dotfiles "Closes #22700" script/guard-x.sh none refuse "a dotfiles size:M PR touching script/guard-* still needs a qa Verdict" "missing Verdict comment"
dm_case 22705 example/repo "Closes #22700" web/m5.tsx none refuse "a non-dotfiles size:M UI PR still needs a qa Verdict (#2525 lane is backend only)" "missing Verdict comment"
dm_case 22706 example/dotfiles "Closes #22592" notes/m6.sh none refuse "a dotfiles size:L PR still needs a qa Verdict" "missing Verdict comment"
dm_case 22707 example/dotfiles "Body" notes/m7.sh none refuse "a dotfiles PR that closes no issue still needs a qa Verdict" "missing Verdict comment"

# 13j. size:M backend lane (#2525), any repo: every closing issue labeled size:M, no UI, sensitive, protected, money or
# *.database.test.* path, and a Strong cross-family cold Review PASS at the head. Anything else still needs a qa Verdict.
# The refused paths are the same list as script/tests/test_fleet_watch_2525.py REFUSED_PATHS.
echo size:M > "$so_dir/issue-25250.labels"; echo 'no secops line' > "$so_dir/issue-25250.txt"
printf 'size:M\ndesign:review\n' > "$so_dir/issue-25251.labels"; echo 'no secops line' > "$so_dir/issue-25251.txt"
echo size:M > "$so_dir/issue-25252.labels"; printf 'Simulator: yes\n' > "$so_dir/issue-25252.txt"
echo 'no secops line' > "$so_dir/issue-25253.txt"
mb_n=25300
mb_case() { # <issue> <file> <review model> <builder model> <expect ship|refuse> <label>
  local issue=$1 f=$2 model=$3 builder=$4 expect=$5 label=$6 h n
  mb_n=$((mb_n + 1)); n=$mb_n
  mf_pr_add "$n" "feat-mb-$n" "$(printf 'Closes #%s\nBuilder: agent=%s model=%s\n' "$issue" "${builder%%/*}" "${builder#*/}")" "$f"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); set_checks "$n" "$green_checks"
  gh pr comment "$n" --repo example/repo --body "Review: PASS head=$h model=$model" >/dev/null
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG" && grep -q 'size:M backend' <<<"$SHIP_OUT"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
mb_case 25250 src/lib/parse.ts gemini-4-neon-high claude/opus ship "a size:M backend PR merges on a Strong cross-family Review PASS with no qa Verdict"
mb_case 25250 src/lib/parse2.ts gemini-4-neon-high claude/opus ship "a gemini-4-neon-high Review PASS of a Claude build is Strong cross-family"
mb_case 25250 src/lib/parse3.ts claude-opus-5-5 antigravity/gemini-4-neon-high ship "an Opus Review PASS of a Gemini build is Strong cross-family"
for mb_model in sonnet grok-4.7 gpt-6-luna carried; do
  mb_case 25250 src/lib/parse.ts "$mb_model" claude/opus refuse "a size:M backend PR with a $mb_model Review (not Strong) needs a qa Verdict"
done
mb_case 25250 src/lib/parse.ts fable claude/opus refuse "a same-family Strong Review (fable of a Claude build) needs a qa Verdict"
mb_case 25251 src/lib/parse.ts gemini-4-neon-high claude/opus refuse "a design:review issue needs a qa Verdict"
mb_case 25252 src/lib/parse.ts gemini-4-neon-high claude/opus refuse "an issue with a Simulator: yes line needs a qa Verdict"
mb_case 25253 src/lib/parse.ts gemini-4-neon-high claude/opus refuse "an issue with no size:M label needs a qa Verdict"
for mb_path in src/app/page.ts src/components/Button.ts web/src/view.tsx web/styles/site.css ios/App/main.swift \
    android/app/Main.java src/locales/en.json src/lib/payments/charge.ts src/lib/auth/session.ts prisma/schema.prisma \
    prisma/migrations/1/migration.sql .claude/settings.json .agents/skills/x/run.sh script/ship.sh script/lib/money-paths.sh \
    script/lib/protected-paths.sh .github/workflows/ci.yml src/lib/order.database.test.ts; do
  mb_case 25250 "$mb_path" gemini-4-neon-high claude/opus refuse "a size:M PR touching $mb_path needs a qa Verdict"
done

# 13k. Sweep caps (#2971): a PR closing an issue with a Sweep: line stays within 15 non-test files and 150 non-test lines.
echo size:M > "$so_dir/issue-29710.labels"; printf 'Sweep: replace the old spinner\r\nSize: M\r\n' > "$so_dir/issue-29710.txt"
echo size:S > "$so_dir/issue-29711.labels"; cp "$so_dir/issue-29710.txt" "$so_dir/issue-29711.txt"
echo size:M > "$so_dir/issue-29712.labels"; printf -- '- `Sweep:` briefs must declare Size M\n```\nSweep: example\n```\n' > "$so_dir/issue-29712.txt"
sw_n=29720
sw_case() { # <issue> <files json> <Verdict result or none> <expect ship|refuse> <label> [text]
  local issue=$1 files=$2 res=$3 expect=$4 label=$5 text=${6:-} h n
  sw_n=$((sw_n + 1)); n=$sw_n
  mf_pr_add "$n" "feat-sw-$n" "Closes #$issue" "$(jq -r '.[0].filename' <<<"$files")"
  jq --argjson f "$files" '.files = $f' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); mf_self_review "$n" "$h" cursor/grok-4.7-high; set_checks "$n" "$green_checks"
  gh pr comment "$n" --repo example/repo --body "Review: PASS head=$h model=opus" >/dev/null
  [ "$res" = none ] || post_verdict "$n" "$res" "$h"
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$text" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then ok "$label"; else bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
sw_files() { # <count> <lines in the first file> [extra rows]: one line in each other file
  jq -nc --argjson n "$1" --argjson l "$2" --argjson x "${3:-[]}" \
    '[range($n) | {filename: "notes/sw\($n)-\($l)-\(.).sh", additions: (if . == 0 then $l else 1 end), deletions: 0}] + $x'
}
sw_extra='[{"filename":"src/tests/spinner.test.ts","additions":400,"deletions":0},{"filename":"changelog.d/1-x.md","additions":3,"deletions":0}]'
sw_case 29710 "$(sw_files 15 136 "$sw_extra")" PASS ship "a sweep of 15 files and 150 lines ships, its test and fragment not counted"
sw_case 29710 "$(sw_files 16 1)" PASS refuse "a sweep of 16 files refuses" "changes 16 non-test files"
sw_case 29710 "$(sw_files 15 137)" PASS refuse "a sweep of 151 lines refuses" "151 non-test lines"
sw_case 29710 '[{"filename":"notes/a.sh","additions":75,"deletions":76}]' PASS refuse "deleted lines count toward the sweep cap" "151 non-test lines"
sw_case 29710 '[{"filename":"notes/a.sh"}]' PASS refuse "a sweep with no line counts refuses" "cannot count the changed lines"
sw_case 29710 "$(sw_files 15 1 '[{"filename":"src/tests/f.sh","previous_filename":"src/f.sh","additions":0,"deletions":0}]')" PASS refuse "a file renamed into tests counts toward the sweep cap" "changes 16 non-test files"
sw_case 29712 "$(sw_files 16 200)" PASS ship "an issue that only mentions Sweep: in prose or a fence has no cap"
sw_case 29711 '[{"filename":"notes/sw-small.sh","additions":1,"deletions":1}]' none ship "a size:S sweep with no UI path keeps the size:S lane"
# Q2A: a UI sweep needs a cross-family verifier in every lane.
sw_ui='[{"filename":"web/src/view.tsx","additions":1,"deletions":1}]'
sw_case 29710 "$sw_ui" none refuse "a size:M UI sweep with no Verdict refuses" "missing Verdict comment"
sw_case 29711 "$sw_ui" none refuse "a size:S UI sweep with no Verdict refuses" "missing Verdict comment"
sw_case 29711 "$sw_ui" PASS ship "a UI sweep with a cross-family Verdict ships"
mech_case 29790 refuse "mechanical cannot land a UI sweep" "cannot land a UI sweep" "$SUBST" web/src/view.tsx "" "Closes #29710"
mech_case 29791 ship "mechanical lands a sweep with no UI path" "" "$SUBST" "" "" "Closes #29710"

# #3537: a code block opened on a bullet line hides only its own lines, so the notes after it still need an answer.
bullet_fence_case() { # <pr> <note count> <name> <verdict body>; one answer short refuses, the last answer ships
  local n=$1 want=$2 name=$3 h i answers=""
  mf_pr_add "$n" "feat-bullet-fence-$n" "Body"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json")
  mf_self_review "$n" "$h"
  set_checks "$n" "$green_checks"
  gh pr comment "$n" --repo example/repo \
    --body "Verdict: PASS+NOTES head=$h verifier=ctx_verifier author=ctx_author agent=claude model=opus"$'\n\n'"$4" >/dev/null
  for ((i = 1; i < want; i++)); do answers+="verified safe: answer $i"$'\n'; done
  [ -z "$answers" ] || gh pr comment "$n" --repo example/repo --body "$answers" >/dev/null
  : > "$MF_GH_LOG"
  run_ship --repo example/repo --pr "$n"
  if [ "$SHIP_RC" -ne 0 ] && grep -Fq "PASS+NOTES has $want note(s), only $((want - 1)) addressed" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
    ok "$name: one answer short refuses"
  else
    bad "$name: one answer short refuses" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
  gh pr comment "$n" --repo example/repo --body "verified safe: last answer" >/dev/null
  run_ship --repo example/repo --pr "$n"
  if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n " "$MF_GH_LOG"; then ok "$name: the last answer ships"
  else bad "$name: the last answer ships" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
bullet_fence_case 35371 3 "a note between a bullet code block and a second block counts" \
  $'Notes:\n- ```sh\n  echo one\n  ```\n\nPlain note\n\n- Last note\n  ```sh\n  echo two\n  ```'
bullet_fence_case 35372 3 "a note after a bullet code block closed at the line start counts" \
  $'Notes:\n1. ```sh\necho one\n```\n\nPlain note\n\n2. Last note\n```sh\necho two\n```'
bullet_fence_case 35373 2 "text inside a closed bullet code block is not a note" \
  $'Notes:\n- ```sh\n  echo one\n\n  - echo two\n\n  echo three\n  ```\n- Plain note'
bullet_fence_case 35374 3 "a bullet that starts with inline code opens no block" \
  $'Notes:\n- ```x``` is unused\n- Plain note\n- Last note\n  ```sh\n  echo two\n  ```'
bullet_fence_case 35375 3 "an unclosed bullet code block ends at the next bullet" \
  $'Notes:\n- ```sh\n  echo one\n- Plain note\n- Last note\n  ```sh\n  echo two\n  ```'
bullet_fence_case 35376 2 "a bullet code block under a bare Note: keeps the next bullet" \
  $'Summary.\n\nNote:\n- ```sh\n  echo one\n  ```\n- Plain note'
bullet_fence_case 35377 3 "a # comment in an unindented bullet code block is not a heading" \
  $'Notes:\n1. ```sh\n# check build\necho one\n```\n\nPlain note\n\n2. Last note\n```sh\necho two\n```'
bullet_fence_case 35378 3 "a dash line in an unindented bullet code block is not a note" \
  $'Notes:\n1. ```diff\n- old_call()\n```\n\nPlain note\n\n2. Last note\n```sh\necho two\n```'
bullet_fence_case 35379 3 "an issue number in a bullet code block answers nothing" \
  $'Notes:\n1. ```sh\necho "fix #123"\n```\n\nPlain note\n\n2. Last note\n```sh\necho two\n```'
bullet_fence_case 35380 2 "a Note: line in a bullet code block is not a note" \
  $'Notes:\n1. ```sh\nNote: output\n```\n- Plain note'
bullet_fence_case 35381 3 "a shorter fence inside a bullet code block does not end it" \
  $'Notes:\n- ````md\n```sh\necho one\n```\n````\n\nPlain note\n\n- Last note\n````md\necho two\n````'
bullet_fence_case 35382 3 "a plain note after an unclosed bullet code block counts" \
  $'Notes:\n- ```sh\n  echo one\n\nPlain note\n\n- Last note\n  ```sh\n  echo two\n  ```'
bullet_fence_case 35383 3 "a plain note between an unclosed bullet code block and a bare fence counts" \
  $'Notes:\n- ```sh\n  echo one\n\nPlain note\n\n- Last note\n  ```\n  echo two\n  ```'
bullet_fence_case 35384 1 "text after an unclosed bullet code block does not answer a bare Note:" \
  $'Summary.\n\nNote:\n- ```sh\n  echo one\n\nFixed #123 in an earlier change.\n\n```sh\necho two\n```'
bullet_fence_case 35385 1 "a Checked: label after an unclosed bullet code block ends the notes" \
  $'Notes:\n- ```sh\n  echo one\n\nChecked:\n- ran unit tests\n- ran lint\n```sh\necho ok\n```'
bullet_fence_case 35386 3 "a bullet that starts with inline tildes opens no block" \
  $'Notes:\n- ~~~x~~~ is unused\n\nPlain note\n\n- Last note\n  ~~~\n  echo two\n  ~~~'

# #1325: an unreachable dotfiles remote adds nothing to ship output.
run_ship --repo example/repo --pr 1
if grep -q 'session-sync:' <<<"$SHIP_OUT"; then bad "ship output is free of session-sync notices" "$SHIP_OUT"; else ok "ship output is free of session-sync notices"; fi
# #1326: a cwd outside any git repo is named, not reported as an unreadable head.
SHIP_OUT=$(cd "$MF_DIR" && bash "$here/ship.sh" --repo example/repo --pr 1 2>&1); SHIP_RC=$?
if [ "$SHIP_RC" -ne 0 ] && grep -q 'run from inside the repo checkout (cwd is not a git repo)' <<<"$SHIP_OUT" && ! grep -q 'cannot read head' <<<"$SHIP_OUT"; then ok "ship from a non-git cwd names the cwd"
else bad "ship from a non-git cwd names the cwd" "rc=$SHIP_RC out=$SHIP_OUT"; fi

rm -rf "$so_dir"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
