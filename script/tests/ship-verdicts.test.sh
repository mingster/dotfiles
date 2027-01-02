#!/usr/bin/env bash
# Which Reviews and Verdicts ship.sh counts: --verdict-from, a mergeable reread, an answered Review FAIL, and the
# secops-finops Verdict.
# Split from ship.test.sh so the parts run on different CI shards (#2900).
# The fixture copies ship.config.example.json: a change to it selects the tests that name it, so keep the name here.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh disable=SC1091
. "$here/tests/lib/asdf-pin.sh"
# shellcheck source=script/tests/lib/ship-fixture.sh disable=SC1091
. "$here/tests/lib/ship-fixture.sh"

# --verdict-from: generated team copies land on the Verdict of the matching MERGED dotfiles PR (ported from the old merge script)
{
  ship_generated_copies_setup
  src MERGED "$(one "$GOOD")"
  vf "verdict-from refuses without local config" 1 "no configured verdict_from_repos"
  printf '{"verdict_from_repos":["example/repo","acme/project-beta"]}\n' > "$fx/script/ship.local.json"
  vf "generated copies land on the dotfiles PR Verdict" 0 "generated team copies"
  vf "verdict-from refuses an unconfigured repo" 1 "repo is not configured" other/repo
  src OPEN "$(one "$GOOD")";  vf "verdict-from refuses an unmerged dotfiles PR" 1 "not MERGED"
  src MERGED "$(one "$BADF")"; vf "verdict-from refuses a FAIL Verdict" 1 "no passing Verdict"
  src MERGED "$(one "${GOOD//$DH/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb}")"; vf "verdict-from refuses a Verdict for another head" 1 "no passing Verdict"
  src MERGED "$(jq -nc --arg g "$GOOD" --arg f "$BADF" '[{body:$g},{body:$f}]')"; vf "verdict-from: a newer FAIL beats an older PASS" 1 "FAIL Verdict"
  src MERGED "$(jq -nc --arg g "$GOOD" --arg f "$BADF" '[{body:$f},{body:$g}]')"; vf "verdict-from: an older FAIL beside a newer PASS refuses" 1 "FAIL Verdict"
  src MERGED "$(jq -nc --arg g "$GOOD" '[{body:$g,edited:true}]')"; vf "verdict-from: an edited Verdict is refused" 1 "edited or minimized"
  src MERGED "$(jq -nc --arg g "$GOOD" '[{body:$g,minimized:true}]')"; vf "verdict-from: a minimized Verdict is refused" 1 "edited or minimized"
  src MERGED "$(jq -nc --arg g "$GOOD" '[{body:$g,edited:true},{body:$g}]')"; vf "verdict-from: a fresh Verdict after an edited one lands" 0 "generated team copies"
  src MERGED "$(jq -nc --arg g "$GOOD" --arg f "$BADF" '[{body:$f,edited:true},{body:$g}]')"; vf "verdict-from: an edited FAIL still refuses" 1 "FAIL Verdict"
  src MERGED "$(one "Verdict: PASS head=$DH verifier=ctx_verify author=ctx_verify agent=claude model=opus")"; vf "verdict-from: author equal to verifier is refused" 1 "author cannot supply"
  src MERGED "$(one "Verdict: PASS head=$DH verifier=ctx_verify author=ctx_author")"; vf "verdict-from: a Verdict without agent and model is refused" 1 "does not record the verifier agent and model"
  src MERGED "$(one "$GOOD")" "Builder: agent=claude model=opus"; vf "verdict-from: verifier with the builder's agent and model is refused" 1 "same agent and model as the builder"
  src MERGED "$(one "$GOOD")" "no builder here"; vf "verdict-from: a source PR without a Builder line is refused" 1 "no 'Builder: agent=<agent> model=<model>' line"
  src MERGED "$(one "$GOOD")"
  # The sync result equals the origin/main render, so the verdict lane does not call it a hand edit.
  # The Verdict gate still applies.
  : > "$MF_GH_LOG"; SHIP_OUT=$(bash "$fx/script/ship.sh" --repo example/repo --pr 200 2>&1); SHIP_RC=$?
  if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT" && ! grep -Fq "edits generated team copy" <<<"$SHIP_OUT"; then
    ok "render-equal generated copies pass the verdict lane and still need a Verdict"
  else
    bad "render-equal generated copies pass the verdict lane and still need a Verdict" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
  # Header string alone is not a generated copy
  g checkout -q -B feat-gen "$base_sha"
  printf '<!-- Generated from dotfiles templates/agent-team/.agents/skills/x by script/sync-team-skills.sh, do not edit. -->\n' > "$MF_REPO/spoof.md"
  g add -A && g commit -qm spoof && sp=$(g rev-parse HEAD)
  mkpr 200 "$sp" '["spoof.md"]' "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses a file that only carries the header string" 1 "spoof.md is not"
  # Hand edited generated copy fails agent-team.sh check
  g checkout -q -B feat-gen "$base_sha"; echo "hand edit" >> "$MF_REPO/docs/agents/team.md"
  g add -A && g commit -qm edit && he=$(g rev-parse HEAD)
  mkpr 200 "$he" '["docs/agents/team.md"]' "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses a hand edited generated copy" 1 "agent-team.sh check fails"
  # Symlink in a managed path
  g checkout -q -B feat-gen "$base_sha"; ln -sf /etc/passwd "$MF_REPO/docs/agents/team.md"
  g add -A && g commit -qm link && ln_h=$(g rev-parse HEAD)
  mkpr 200 "$ln_h" '["docs/agents/team.md"]' "Body"; set_checks 200 "$green_checks"
  vf "verdict-from refuses a symlink inside a managed path" 1 "refuses symlink"
  # Unmerged template edits must not vouch for themselves
  echo "unmerged template edit" >> "$fx/templates/agent-team/docs/agents/team.md"
  vf "verdict-from refuses when the dotfiles tree differs from origin/main for templates/agent-team" 1 "not at origin/main"
  "$MF_REAL_GIT" -C "$fx" checkout -q -- templates/agent-team
  echo untracked > "$fx/templates/agent-team/untracked-template.md"
  vf "verdict-from refuses an untracked file under templates/agent-team" 1 "not at origin/main"
  rm -f "$fx/templates/agent-team/untracked-template.md"

  # Pinned bump PRs (#1247): the copies are checked against the template at the head's .claude/agent-team-pin.
  fxg() { "$MF_REAL_GIT" -C "$fx" -c user.name=t -c user.email=t@example.invalid "$@"; }
  fx_tpl="$fx/templates/agent-team/docs/agents/team.md"
  pin_p=$(fxg rev-parse HEAD)
  pin_branch() { # <dotfiles dir to sync from> -> sets pin_head, pin_files
    g checkout -q -B feat-gen "$base_sha"
    DOTFILES="$1" bash "$1/script/agent-team.sh" sync "$MF_REPO" --project-name acme >/dev/null 2>&1
  }
  pin_commit() {
    g add -A && g commit -qm bump && g push -q -f origin feat-gen
    pin_head=$(g rev-parse HEAD)
    pin_files=$(g diff --name-only "$base_sha" "$pin_head" | jq -Rsc 'split("\n")[:-1]')
    mkpr 200 "$pin_head" "$pin_files" "Body"; set_checks 200 "$green_checks"
  }
  pin_branch "$fx"; pin_commit
  if [ "$(g show "$pin_head:.claude/agent-team-pin")" = "$pin_p" ]; then
    vf "verdict-from: a bump PR with pin = origin/main passes" 0 "generated team copies"
  else
    bad "verdict-from: a bump PR with pin = origin/main passes" "pin not written: $(g show "$pin_head:.claude/agent-team-pin" 2>&1)"
  fi
  # A template change lands on dotfiles main: the bump PR pinned at the older commit still passes.
  printf '\nA later template change.\n' >> "$fx_tpl"
  fxg commit -qam 'template change'; fxg update-ref refs/remotes/origin/main HEAD
  vf "verdict-from: a bump PR pinned before a later template change still passes" 0 "generated team copies"
  # A pin that is not an ancestor of dotfiles origin/main.
  pin_branch "$fx"; printf '%s\n' 0123456789abcdef0123456789abcdef01234567 > "$MF_REPO/.claude/agent-team-pin"; pin_commit
  vf "verdict-from: a non-ancestor pin is refused" 1 "not an ancestor of dotfiles origin/main"
  # Copies rendered from the newer template but pinned at the older commit do not match the render at the pin.
  pin_branch "$fx"; printf '%s\n' "$pin_p" > "$MF_REPO/.claude/agent-team-pin"; pin_commit
  vf "verdict-from: a copy that does not match the render at the pin is refused" 1 "agent-team.sh check fails"
  fxg checkout -q "$pin_p" -- templates; fxg commit -qam "restore template"; fxg update-ref refs/remotes/origin/main HEAD
  g checkout -q -B feat-gen "$base_sha"
} </dev/null

# GitHub reports mergeable UNKNOWN until it has calculated the merge. ship.sh rereads, then refuses.
mergeable_pr() { # <number> <branch>
  mf_pr_add "$1" "$2" "Body"
  local h
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$1.json")
  mf_self_review "$1" "$h"
  set_checks "$1" "$green_checks"
  post_verdict "$1" PASS "$h"
  jq '.mergeable = "UNKNOWN"' "$MF_GH_DIR/pr-$1.json" > "$MF_GH_DIR/pr-$1.json.tmp" && mv "$MF_GH_DIR/pr-$1.json.tmp" "$MF_GH_DIR/pr-$1.json"
}

mergeable_pr 3019 feat-unknown-then-mergeable
: > "$MF_GH_LOG"
: > "$MF_REST_LOG"
printf '2\n' > "$MF_GH_DIR/flip-mergeable-3019"
rm -f "$MF_GH_DIR/flip-mergeable-3019.count"
SHIP_OUT=$(
  SHIP_MERGEABLE_WAIT=0 SHIP_MERGEABLE_REREADS=3 \
  bash "$here/ship.sh" --repo example/repo --pr 3019 2>&1
)
SHIP_RC=$?
rm -f "$MF_GH_DIR/flip-mergeable-3019" "$MF_GH_DIR/flip-mergeable-3019.count"
views_before_merge=$(grep -c '^GET /repos/example/repo/pulls/3019 ' "$MF_REST_LOG" || true)
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 3019\ as\ [0-9a-f]{40}$ ]] \
  && [ "${views_before_merge:-0}" -ge 3 ] \
  && grep -q "gh pr merge 3019 --repo example/repo --squash --match-head-commit" "$MF_GH_LOG"; then
  ok "UNKNOWN mergeable rereads and then merges"
else
  bad "UNKNOWN mergeable rereads and then merges" "rc=$SHIP_RC views=${views_before_merge:-0} out=$SHIP_OUT"
fi

mergeable_pr 3020 feat-unknown-stays
: > "$MF_GH_LOG"
: > "$MF_REST_LOG"
SHIP_OUT=$(SHIP_MERGEABLE_WAIT=0 SHIP_MERGEABLE_REREADS=3 bash "$here/ship.sh" --repo example/repo --pr 3020 2>&1)
SHIP_RC=$?
unknown_views=$(grep -c '^GET /repos/example/repo/pulls/3020 ' "$MF_REST_LOG" || true)
if [ "$SHIP_RC" -ne 0 ] && [ "$unknown_views" -ge 2 ] && [ "$unknown_views" -le 5 ] \
  && grep -Fq "mergeable=UNKNOWN" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "UNKNOWN mergeable rereads a few times and then refuses"
else
  bad "UNKNOWN mergeable rereads a few times and then refuses" "rc=$SHIP_RC views=$unknown_views out=$SHIP_OUT"
fi

# 1200. The default wait is 4 s and 15 rereads (60 s in all), not 20 s and 3.
mergeable_pr 3021 feat-unknown-default-wait
: > "$MF_GH_LOG"
mkdir -p "$MF_DIR/sleepbin"
printf '#!/usr/bin/env bash\necho "$1" >> "%s/sleeps"\n' "$MF_DIR" > "$MF_DIR/sleepbin/sleep"
chmod +x "$MF_DIR/sleepbin/sleep"
: > "$MF_DIR/sleeps"
SHIP_OUT=$(env -u SHIP_MERGEABLE_WAIT -u SHIP_MERGEABLE_REREADS PATH="$MF_DIR/sleepbin:$PATH" bash "$here/ship.sh" --repo example/repo --pr 3021 2>&1)
SHIP_RC=$?
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <"$MF_DIR/sleeps" | tr -d ' ')" = 15 ] && [ "$(sort -u "$MF_DIR/sleeps")" = 4 ]; then
  ok "default mergeable wait is 4 s with 15 rereads"
else
  bad "default mergeable wait is 4 s with 15 rereads" "rc=$SHIP_RC sleeps=$(tr '\n' ' ' <"$MF_DIR/sleeps") out=$SHIP_OUT"
fi

# A Review: FAIL at the merge head blocks the merge. A later Verdict: PASS does not
# cover it. A later Review: PASS for that head, or a Countersign, does (#1070).
code_head() { # <pr> <branch>
  mf_pr_add "$1" "$2" "Body"
  local h
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$1.json")
  mf_self_review "$1" "$h"
  set_checks "$1" "$green_checks"
  printf '%s\n' "$h"
}

h1070=$(code_head 1070 feat-review-fail-verdict)
gh pr comment 1070 --repo example/repo --body "Review: FAIL head=$h1070" >/dev/null
post_verdict 1070 PASS "$h1070"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1070
if [ "$SHIP_RC" -ne 0 ] && [ "$(wc -l <<<"$SHIP_OUT" | tr -d ' ')" -eq 1 ] \
  && grep -Fq "Review: FAIL at head ${h1070:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "Review FAIL at head then Verdict PASS refuses"
else
  bad "Review FAIL at head then Verdict PASS refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1071=$(code_head 1071 feat-review-pass-only)
gh pr comment 1071 --repo example/repo --body "Review: PASS head=$h1071" >/dev/null
post_verdict 1071 PASS "$h1071"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1071
if [ "$SHIP_RC" -eq 0 ] && [[ "$SHIP_OUT" =~ ^shipped\ PR\ 1071\ as\ [0-9a-f]{40}$ ]] \
  && grep -q "gh pr merge 1071 --repo example/repo --squash --match-head-commit $h1071" "$MF_GH_LOG"; then
  ok "a PR whose only Review at the head is PASS still merges"
else
  bad "a PR whose only Review at the head is PASS still merges" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1072=$(code_head 1072 feat-review-fail-then-pass)
gh pr comment 1072 --repo example/repo --body "Review: FAIL head=$h1072 model=opus" >/dev/null
gh pr comment 1072 --repo example/repo --body "Review: PASS head=$h1072 model=opus" >/dev/null
post_verdict 1072 PASS "$h1072"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1072
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1072 --repo example/repo --squash --match-head-commit $h1072" "$MF_GH_LOG"; then
  ok "a later Review PASS for the same head covers an earlier Review FAIL"
else
  bad "a later Review PASS for the same head covers an earlier Review FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1073=$(code_head 1073 feat-review-fail-countersign)
gh pr comment 1073 --repo example/repo --body "Review: FAIL head=$h1073" >/dev/null
gh pr comment 1073 --repo example/repo --body "Countersign: Elon head=$h1073 reason=covered the review fail" >/dev/null
post_verdict 1073 PASS "$h1073"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1073
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1073 --repo example/repo --squash --match-head-commit $h1073" "$MF_GH_LOG"; then
  ok "a Countersign covers a Review FAIL at the head"
else
  bad "a Countersign covers a Review FAIL at the head" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1074=$(code_head 1074 feat-review-fail-other-head)
other1074=$(printf 'd%.0s' {1..40})
gh pr comment 1074 --repo example/repo --body "Review: FAIL head=$other1074" >/dev/null
post_verdict 1074 PASS "$h1074"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1074
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1074 --repo example/repo --squash --match-head-commit $h1074" "$MF_GH_LOG"; then
  ok "a Review FAIL at another head does not block"
else
  bad "a Review FAIL at another head does not block" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1075=$(code_head 1075 feat-review-fail-again)
gh pr comment 1075 --repo example/repo --body "Review: FAIL head=$h1075 model=opus" >/dev/null
gh pr comment 1075 --repo example/repo --body "Review: PASS head=$h1075 model=opus" >/dev/null
gh pr comment 1075 --repo example/repo --body "Review: FAIL head=$h1075 model=opus" >/dev/null
post_verdict 1075 PASS "$h1075"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1075
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1075:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a Review FAIL after a Review PASS still refuses"
else
  bad "a Review FAIL after a Review PASS still refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1076=$(code_head 1076 feat-review-edited-pass)
gh pr comment 1076 --repo example/repo --body "Review: FAIL head=$h1076 model=opus" >/dev/null
gh pr comment 1076 --repo example/repo --body "Review: PASS head=$h1076 model=opus" >/dev/null
mf_comment_flag 1076 1 edited true
post_verdict 1076 PASS "$h1076"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1076
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1076:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "an edited Review PASS does not cover a Review FAIL"
else
  bad "an edited Review PASS does not cover a Review FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# A Review PASS from another model does not cover a Review FAIL at the head (#1770).
h1770=$(code_head 1770 feat-split-review)
gh pr comment 1770 --repo example/repo --body "Review: FAIL head=$h1770 model=gemini" >/dev/null
gh pr comment 1770 --repo example/repo --body "Review: PASS head=$h1770 model=opus" >/dev/null
post_verdict 1770 PASS "$h1770"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1770
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1770:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a Review PASS from another model does not cover a Review FAIL"
else
  bad "a Review PASS from another model does not cover a Review FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1771=$(code_head 1771 feat-split-review-same-model)
gh pr comment 1771 --repo example/repo --body "Review: FAIL head=$h1771 model=gemini" >/dev/null
gh pr comment 1771 --repo example/repo --body "Review: PASS head=$h1771 model=gemini" >/dev/null
post_verdict 1771 PASS "$h1771"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1771
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1771 --repo example/repo --squash --match-head-commit $h1771" "$MF_GH_LOG"; then
  ok "a later Review PASS from the model that posted the FAIL covers it"
else
  bad "a later Review PASS from the model that posted the FAIL covers it" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1772=$(code_head 1772 feat-split-review-answered)
gh pr comment 1772 --repo example/repo --body "Review: FAIL head=$h1772 model=gemini
- the total ignores the discount" >/dev/null
gh pr comment 1772 --repo example/repo --body "Review: PASS head=$h1772 model=opus" >/dev/null
gh pr comment 1772 --repo example/repo --body "Verdict: PASS head=$h1772 verifier=ctx_verifier author=ctx_author agent=claude model=opus

> Review: FAIL head=$h1772 model=gemini
Does not hold: the discount is applied in cart.php line 40, the test covers it." >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1772
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1772 --repo example/repo --squash --match-head-commit $h1772" "$MF_GH_LOG"; then
  ok "a Verdict that quotes the Review FAIL and says why it does not hold ships"
else
  bad "a Verdict that quotes the Review FAIL and says why it does not hold ships" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1773=$(code_head 1773 feat-split-review-quote-no-reason)
gh pr comment 1773 --repo example/repo --body "Review: FAIL head=$h1773 model=gemini" >/dev/null
gh pr comment 1773 --repo example/repo --body "Review: PASS head=$h1773 model=opus" >/dev/null
gh pr comment 1773 --repo example/repo --body "Verdict: PASS head=$h1773 verifier=ctx_verifier author=ctx_author agent=claude model=opus

> Review: FAIL head=$h1773 model=gemini" >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1773
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1773:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a Verdict that quotes the Review FAIL with no reason does not cover it"
else
  bad "a Verdict that quotes the Review FAIL with no reason does not cover it" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Every FAIL at the head needs covering, and only the newest Verdict can answer one (#1770).
h1774=$(code_head 1774 feat-two-fails)
gh pr comment 1774 --repo example/repo --body "Review: FAIL head=$h1774 model=gemini" >/dev/null
gh pr comment 1774 --repo example/repo --body "Review: FAIL head=$h1774 model=opus" >/dev/null
gh pr comment 1774 --repo example/repo --body "Review: PASS head=$h1774 model=opus" >/dev/null
post_verdict 1774 PASS "$h1774"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1774
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1774:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "covering only the newest of two Review FAILs still refuses"
else
  bad "covering only the newest of two Review FAILs still refuses" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1775b=$(code_head 1777 feat-superseded-answer)
gh pr comment 1777 --repo example/repo --body "Review: FAIL head=$h1775b model=gemini" >/dev/null
gh pr comment 1777 --repo example/repo --body "Verdict: PASS head=$h1775b verifier=ctx_verifier author=ctx_author agent=claude model=opus

> Review: FAIL head=$h1775b model=gemini
Does not hold: covered by the cart test." >/dev/null
post_verdict 1777 PASS "$h1775b"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1777
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1775b:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "an older answering Verdict superseded by a plain Verdict does not cover the FAIL"
else
  bad "an older answering Verdict superseded by a plain Verdict does not cover the FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# One Does not hold line answers only the FAIL it follows (#1770).
h1778=$(code_head 1778 feat-two-fails-one-reason)
gh pr comment 1778 --repo example/repo --body "Review: FAIL head=$h1778 model=gemini" >/dev/null
gh pr comment 1778 --repo example/repo --body "Review: FAIL head=$h1778 model=opus" >/dev/null
gh pr comment 1778 --repo example/repo --body "Verdict: PASS head=$h1778 verifier=ctx_verifier author=ctx_author agent=claude model=opus

> Review: FAIL head=$h1778 model=gemini
Does not hold: covered by the cart test.
> Review: FAIL head=$h1778 model=opus" >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1778
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1778:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "one Does not hold line does not answer a second quoted Review FAIL"
else
  bad "one Does not hold line does not answer a second quoted Review FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# Split review in reverse order: Review: PASS (opus) first, then Review: FAIL (gemini) at the same head (#1772 note 3).
h1779=$(code_head 1779 feat-split-review-pass-first)
gh pr comment 1779 --repo example/repo --body "Review: PASS head=$h1779 model=opus" >/dev/null
gh pr comment 1779 --repo example/repo --body "Review: FAIL head=$h1779 model=gemini
- the total ignores the discount" >/dev/null
post_verdict 1779 PASS "$h1779"
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1779
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1779:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a plain Verdict does not cover a Review FAIL posted after an earlier Review PASS from another model"
else
  bad "a plain Verdict does not cover a Review FAIL posted after an earlier Review PASS from another model" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1780=$(code_head 1780 feat-split-review-pass-first-answered)
gh pr comment 1780 --repo example/repo --body "Review: PASS head=$h1780 model=opus" >/dev/null
gh pr comment 1780 --repo example/repo --body "Review: FAIL head=$h1780 model=gemini
- the total ignores the discount" >/dev/null
gh pr comment 1780 --repo example/repo --body "Verdict: PASS head=$h1780 verifier=ctx_verifier author=ctx_author agent=claude model=opus

> Review: FAIL head=$h1780 model=gemini
Does not hold: the discount is applied in cart.php line 40, the test covers it." >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1780
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1780 --repo example/repo --squash --match-head-commit $h1780" "$MF_GH_LOG"; then
  ok "a Verdict that quotes a Review FAIL posted after an earlier Review PASS from another model ships"
else
  bad "a Verdict that quotes a Review FAIL posted after an earlier Review PASS from another model ships" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# A role= Verdict (secops-finops) is ignored by the Review FAIL cover check, like load_newest_verdict (#2361).
h1781=$(code_head 1781 feat-review-fail-roled-later)
gh pr comment 1781 --repo example/repo --body "Review: FAIL head=$h1781 model=gemini" >/dev/null
gh pr comment 1781 --repo example/repo --body "Review: PASS head=$h1781 model=opus" >/dev/null
gh pr comment 1781 --repo example/repo --body "Verdict: PASS head=$h1781 verifier=ctx_verifier author=ctx_author agent=claude model=opus

> Review: FAIL head=$h1781 model=gemini
Does not hold: covered by the cart test." >/dev/null
gh pr comment 1781 --repo example/repo --body "Verdict: PASS head=$h1781 verifier=ctx_secops author=ctx_author agent=claude model=opus role=secops-finops" >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1781
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1781 --repo example/repo --squash --match-head-commit $h1781" "$MF_GH_LOG"; then
  ok "a later role=secops-finops Verdict does not hide the qa Verdict's Does not hold override"
else
  bad "a later role=secops-finops Verdict does not hide the qa Verdict's Does not hold override" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1782=$(code_head 1782 feat-review-fail-roled-waive)
gh pr comment 1782 --repo example/repo --body "Review: FAIL head=$h1782 model=gemini" >/dev/null
gh pr comment 1782 --repo example/repo --body "Review: PASS head=$h1782 model=opus" >/dev/null
post_verdict 1782 PASS "$h1782"
gh pr comment 1782 --repo example/repo --body "Verdict: PASS head=$h1782 verifier=ctx_secops author=ctx_author agent=claude model=opus role=secops-finops

> Review: FAIL head=$h1782 model=gemini
Does not hold: covered by the cart test." >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1782
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1782:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a role=secops-finops Verdict does not waive an uncovered Review FAIL"
else
  bad "a role=secops-finops Verdict does not waive an uncovered Review FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# #3581: a Verdict with same-family-different-model at the end of its first line answers a Review FAIL,
# while any other trailing word on the Verdict line is not accepted.
mf_pr_add 1783 feat-review-fail-tagged-verdict "Body"
h1783=$(jq -r .headRefOid "$MF_GH_DIR/pr-1783.json")
mf_self_review 1783 "$h1783" claude/sonnet
set_checks 1783 "$green_checks"
gh pr comment 1783 --repo example/repo --body "Review: FAIL head=$h1783 model=gemini" >/dev/null
gh pr comment 1783 --repo example/repo --body "Review: PASS head=$h1783 model=opus" >/dev/null
gh pr comment 1783 --repo example/repo --body "Verdict: PASS head=$h1783 verifier=ctx_verifier author=ctx_author agent=claude model=opus same-family-different-model

> Review: FAIL head=$h1783 model=gemini
Does not hold: covered by the cart test." >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1783
if [ "$SHIP_RC" -eq 0 ] && grep -q "gh pr merge 1783 --repo example/repo --squash --match-head-commit $h1783" "$MF_GH_LOG"; then
  ok "a Verdict tagged same-family-different-model on its first line answers a Review FAIL"
else
  bad "a Verdict tagged same-family-different-model on its first line answers a Review FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

h1784=$(code_head 1784 feat-review-fail-extra-word-verdict)
gh pr comment 1784 --repo example/repo --body "Review: FAIL head=$h1784 model=gemini" >/dev/null
post_verdict 1784 PASS "$h1784"
gh pr comment 1784 --repo example/repo --body "Verdict: PASS head=$h1784 verifier=ctx_verifier author=ctx_author agent=claude model=opus extra-word

> Review: FAIL head=$h1784 model=gemini
Does not hold: covered by the cart test." >/dev/null
: > "$MF_GH_LOG"
run_ship --repo example/repo --pr 1784
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "Review: FAIL at head ${h1784:0:12}" <<<"$SHIP_OUT" \
  && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "a Verdict with any other extra word at the end of its first line does not answer a Review FAIL"
else
  bad "a Verdict with any other extra word at the end of its first line does not answer a Review FAIL" "rc=$SHIP_RC out=$SHIP_OUT"
fi

# #2142: a PR that needs secops merges only with a role=secops-finops Verdict at its head.
so_n=2100
so_case() { # <body> [path]: opens a PR, ready except for Verdicts; sets so_pr, so_head
  so_n=$((so_n + 1)); so_pr=$so_n
  mf_pr_add "$so_pr" "feat-so-$so_pr" "$1" "${2:-so-$so_pr.txt}"
  so_head=$(jq -r .headRefOid "$MF_GH_DIR/pr-$so_pr.json")
  mf_self_review "$so_pr" "$so_head"; set_checks "$so_pr" "$green_checks"
}
so_secops() { # <pr> <result> <head> [verifier] [author] [agent/model, default claude/opus]
  local am=${6:-claude/opus}
  gh pr comment "$1" --repo example/repo --body "Verdict: $2 head=$3 verifier=${4:-ctx_secops} author=${5:-ctx_author} agent=${am%%/*} model=${am#*/} role=secops-finops" >/dev/null
}
so_expect() { # <name> <merged|refused> [message]
  if [ "$2" = merged ]; then
    if [ "$SHIP_RC" -eq 0 ] && [ "$(jq -r .state "$MF_GH_DIR/pr-$so_pr.json")" = MERGED ]; then ok "$1"; else bad "$1" "rc=$SHIP_RC out=$SHIP_OUT"; fi
  elif [ "$SHIP_RC" -ne 0 ] && [ "$(jq -r .state "$MF_GH_DIR/pr-$so_pr.json")" = OPEN ] && grep -q -- "$3" <<<"$SHIP_OUT"; then ok "$1"; else bad "$1" "rc=$SHIP_RC out=$SHIP_OUT"; fi
}
printf 'Secops: required\nmore text\n' > "$so_dir/issue-900.txt"
printf 'plain issue\nSecops: required later\n' > "$so_dir/issue-901.txt"

so_case "Closes #900"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "Secops: required issue with only a qa Verdict refuses" refused 'needs secops-finops Verdict'
run_ship --repo example/repo --pr "$so_pr" --dry-run; so_expect "dry-run reports the secops refusal the same way" refused "needs secops-finops Verdict at ${so_head:0:12}"

so_case "Body" web/src/payments/x.ts; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "money path with only a qa Verdict refuses" refused 'needs secops-finops Verdict'

so_case "Closes #900"; post_verdict "$so_pr" PASS "$so_head"; so_secops "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "qa PASS then secops PASS merges" merged

so_case "Closes #900"; so_secops "$so_pr" PASS+NOTES "$so_head"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "secops PASS+NOTES then qa PASS merges" merged

so_case "Closes #900"; so_secops "$so_pr" PASS "$(jq -r .baseRefOid "$MF_GH_DIR/pr-$so_pr.json")"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "secops PASS at an older head refuses" refused 'needs secops-finops Verdict'

so_case "Closes #900"; so_secops "$so_pr" PASS "$so_head"; post_verdict "$so_pr" PASS "$so_head"; mf_comment_flag "$so_pr" 0 edited true
run_ship --repo example/repo --pr "$so_pr"; so_expect "an edited secops PASS refuses" refused 'needs secops-finops Verdict'
so_case "Closes #900"; so_secops "$so_pr" PASS "$so_head"; post_verdict "$so_pr" PASS "$so_head"; mf_comment_flag "$so_pr" 0 minimized true
run_ship --repo example/repo --pr "$so_pr"; so_expect "a minimized secops PASS refuses" refused 'needs secops-finops Verdict'

so_case "Closes #900"; post_verdict "$so_pr" PASS "$so_head"; so_secops "$so_pr" PASS "$so_head" ctx_same ctx_same
run_ship --repo example/repo --pr "$so_pr"; so_expect "a secops PASS whose verifier is its author refuses" refused 'author cannot supply verifier verdict\|needs secops-finops'

so_case "Closes #901"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a Secops line that is not exact does not need secops" merged

so_case "Body"; post_verdict "$so_pr" PASS "$so_head" ctx_verifier ctx_author none
run_ship --repo example/repo --pr "$so_pr"; so_expect "a Verdict without agent and model still refuses as before" refused 'does not record the verifier agent'

so_case "Closes #902"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a Closes line whose issue cannot be read refuses" refused 'cannot read linked issue #902'

so_case "Body"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a PR that needs no secops merges on a qa PASS" merged

# #2142 redesign: one bug class (an early exit grep in a pipeline under pipefail read as "no match"), plus the reviewer's gaps.
# A long issue body with the Secops line first, and a long file list with the money path first, must not switch the gate off.
{ echo 'Secops: required'; for i in $(seq 1 6000); do echo "filler line $i of a long issue body"; done; } > "$so_dir/issue-903.txt"
so_case "Closes #903"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a long issue body with Secops: required first still refuses" refused 'needs secops-finops Verdict'
so_case "Body" web/payments/x.ts; post_verdict "$so_pr" PASS "$so_head"
jq '.files += [range(0; 6000) | {path: ("docs/long/f\(.).md"), filename: ("docs/long/f\(.).md"), additions: 1, deletions: 0}]' "$MF_GH_DIR/pr-$so_pr.json" > "$MF_GH_DIR/pr-$so_pr.tmp" && mv "$MF_GH_DIR/pr-$so_pr.tmp" "$MF_GH_DIR/pr-$so_pr.json"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a long file list with a money path first still refuses" refused 'needs secops-finops Verdict'

# A later secops FAIL at the same head beats an older secops PASS.
so_case "Closes #900"; so_secops "$so_pr" PASS "$so_head"; so_secops "$so_pr" FAIL "$so_head"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a later secops FAIL beats an older secops PASS" refused 'needs secops-finops Verdict'
# A secops FAIL newest is read as the newest Verdict (the role field parses).
so_case "Closes #900"; post_verdict "$so_pr" PASS "$so_head"; so_secops "$so_pr" FAIL "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a role=secops-finops FAIL newest still refuses, though the qa lane no longer reads it" refused 'needs secops-finops Verdict'
# A role Verdict that is newest goes through the builder check like any Verdict.
so_case "Closes #900"; post_verdict "$so_pr" PASS "$so_head"; so_secops "$so_pr" PASS "$so_head" ctx_secops ctx_author cursor/grok-4.7-high
run_ship --repo example/repo --pr "$so_pr"; so_expect "a secops Verdict from the builder's own agent and model refuses" refused 'same agent and model as the builder'
# Verifier equals author: the secops PASS is older, so only the gate's own check can refuse it.
so_case "Closes #900"; so_secops "$so_pr" PASS "$so_head" ctx_same ctx_same; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "an older secops PASS whose verifier is its author does not count" refused 'needs secops-finops Verdict'

# A FAIL from one role blocks until a later Verdict from that role passes, whatever the other role posts (#2241).
so_case "Closes #900"; post_verdict "$so_pr" FAIL "$so_head"; so_secops "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "qa FAIL then secops PASS at one head refuses" refused 'newest Verdict on PR .* is FAIL\|not answered by a later Verdict from the same role'
so_case "Closes #900"; post_verdict "$so_pr" FAIL "$so_head"; so_secops "$so_pr" PASS "$so_head"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "qa FAIL, secops PASS, qa PASS merges" merged
# An edited qa PASS does not clear the qa FAIL before it, and an edited qa FAIL still blocks (#2241).
so_case "Closes #900"; post_verdict "$so_pr" FAIL "$so_head"; post_verdict "$so_pr" PASS "$so_head"; mf_comment_flag "$so_pr" 1 edited true; so_secops "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "an edited qa PASS does not clear an earlier qa FAIL" refused 'newest Verdict on PR .* is FAIL\|not answered by a later Verdict from the same role'
so_case "Closes #900"; post_verdict "$so_pr" FAIL "$so_head"; mf_comment_flag "$so_pr" 0 edited true; so_secops "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "an edited qa FAIL still blocks" refused 'newest Verdict on PR .* is FAIL\|not answered by a later Verdict from the same role'
so_case "Closes #900"; post_verdict "$so_pr" FAIL "$so_head"; post_verdict "$so_pr" PASS "$so_head"; mf_comment_flag "$so_pr" 1 minimized true; so_secops "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a minimized qa PASS does not clear an earlier qa FAIL" refused 'newest Verdict on PR .* is FAIL\|not answered by a later Verdict from the same role'
# A rename away from a money path is gated on its old path (#2241).
so_case "Body" web/app/x.ts; post_verdict "$so_pr" PASS "$so_head"
jq '.files[0].previous_filename = "web/payments/x.ts"' "$MF_GH_DIR/pr-$so_pr.json" > "$MF_GH_DIR/pr-$so_pr.tmp" && mv "$MF_GH_DIR/pr-$so_pr.tmp" "$MF_GH_DIR/pr-$so_pr.json"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a rename away from a money path needs secops" refused 'needs secops-finops Verdict'

# #3458: test-only and locale-only paths containing billing/payment do NOT trigger secops-finops when zero
# production money paths changed and the linked issue has no Secops: required line.
so_case "Body" web/src/billing/__tests__/plan.test.tsx; post_verdict "$so_pr" PASS "$so_head"
jq '.files = [
  {"filename":"web/src/billing/__tests__/plan.test.tsx","path":"web/src/billing/__tests__/plan.test.tsx","additions":10,"deletions":2},
  {"filename":"web/src/locales/zh-TW/billing.json","path":"web/src/locales/zh-TW/billing.json","additions":4,"deletions":1},
  {"filename":"web/src/payments/checkout.spec.ts","path":"web/src/payments/checkout.spec.ts","additions":5,"deletions":0}
]' "$MF_GH_DIR/pr-$so_pr.json" > "$MF_GH_DIR/pr-$so_pr.tmp" && mv "$MF_GH_DIR/pr-$so_pr.tmp" "$MF_GH_DIR/pr-$so_pr.json"
run_ship --repo example/repo --pr "$so_pr"; so_expect "test-only and locale-only billing/payment paths do not require secops" merged

# Negative path (#3458): adding any production billing/*.ts alongside tests/locales STILL requires secops-finops.
so_case "Body" web/src/billing/__tests__/plan.test.tsx; post_verdict "$so_pr" PASS "$so_head"
jq '.files = [
  {"filename":"web/src/billing/__tests__/plan.test.tsx","path":"web/src/billing/__tests__/plan.test.tsx","additions":10,"deletions":2},
  {"filename":"web/src/locales/zh-TW/billing.json","path":"web/src/locales/zh-TW/billing.json","additions":4,"deletions":1},
  {"filename":"web/src/billing/charge.ts","path":"web/src/billing/charge.ts","additions":8,"deletions":1}
]' "$MF_GH_DIR/pr-$so_pr.json" > "$MF_GH_DIR/pr-$so_pr.tmp" && mv "$MF_GH_DIR/pr-$so_pr.tmp" "$MF_GH_DIR/pr-$so_pr.json"
run_ship --repo example/repo --pr "$so_pr"; so_expect "production billing/*.ts alongside test/locale paths still requires secops" refused 'needs secops-finops Verdict'

# Negative path (#3458): renaming a production billing/*.ts into __tests__/ STILL requires secops-finops via previous_filename.
so_case "Body" web/src/billing/__tests__/charge.test.ts; post_verdict "$so_pr" PASS "$so_head"
jq '.files = [
  {"filename":"web/src/billing/__tests__/charge.test.ts","path":"web/src/billing/__tests__/charge.test.ts","previous_filename":"web/src/billing/charge.ts","additions":1,"deletions":1}
]' "$MF_GH_DIR/pr-$so_pr.json" > "$MF_GH_DIR/pr-$so_pr.tmp" && mv "$MF_GH_DIR/pr-$so_pr.tmp" "$MF_GH_DIR/pr-$so_pr.json"
run_ship --repo example/repo --pr "$so_pr"; so_expect "rename away from production billing/*.ts into __tests__/ still requires secops" refused 'needs secops-finops Verdict'

# Negative path (#3458): test/locale-only paths on a Secops: required issue STILL require secops-finops.
so_case "Closes #900" web/src/billing/__tests__/plan.test.tsx; post_verdict "$so_pr" PASS "$so_head"
jq '.files = [
  {"filename":"web/src/billing/__tests__/plan.test.tsx","path":"web/src/billing/__tests__/plan.test.tsx","additions":10,"deletions":2},
  {"filename":"web/src/locales/zh-TW/billing.json","path":"web/src/locales/zh-TW/billing.json","additions":4,"deletions":1}
]' "$MF_GH_DIR/pr-$so_pr.json" > "$MF_GH_DIR/pr-$so_pr.tmp" && mv "$MF_GH_DIR/pr-$so_pr.tmp" "$MF_GH_DIR/pr-$so_pr.json"
run_ship --repo example/repo --pr "$so_pr"; so_expect "test/locale-only paths on Secops: required issue still require secops" refused 'needs secops-finops Verdict'

# Link forms GitHub accepts: "Closes: #N" and a full issue URL.
so_case "Closes: #900"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "Closes: #N is checked for Secops: required" refused 'needs secops-finops Verdict'
so_case "Fixes https://github.com/example/repo/issues/900"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a full issue URL is checked for Secops: required" refused 'needs secops-finops Verdict'
so_case "Closes: #902"; post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "Closes: #N with an unreadable issue refuses" refused 'cannot read linked issue #902'

# 13i. A role= Verdict never satisfies the un-roled qa Verdict (4a). 4b still reads secops-finops.
so_case "Closes #900"; so_secops "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "Secops: required with only a role=secops-finops PASS refuses until a qa Verdict is posted" refused 'missing Verdict comment'
post_verdict "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "the same PR merges once the un-roled qa PASS is posted" merged
so_case "Body"; so_secops "$so_pr" PASS "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a role=secops-finops PASS alone does not satisfy the qa lane on a plain PR" refused 'missing Verdict comment'
so_case "Closes #900"; post_verdict "$so_pr" PASS "$so_head"; so_secops "$so_pr" FAIL "$so_head"
run_ship --repo example/repo --pr "$so_pr"; so_expect "a role=secops-finops FAIL still blocks beside a qa PASS" refused 'needs secops-finops Verdict\|Verdict FAIL from secops-finops'

# #3183 R19: PASS+NOTES with note lines refuses until every note is addressed with verified safe: or #<issue>.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

- Confirm retry limit" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with unaddressed note refuses" refused 'PASS+NOTES'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3 in unit test" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES merges once note is addressed" merged

# #3183 R19 rework: in docs and small lanes, a cold Review: PASS must not bypass unaddressed PASS+NOTES at the same head.
printf 'plain size:S issue\n' > "$so_dir/issue-903.txt"
printf 'size:S\n' > "$so_dir/issue-903.labels"
so_case "Closes #903" "small-note.sh"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

- Check retry backoff under load" >/dev/null
gh pr comment "$so_pr" --repo example/repo --body "Review: PASS head=$so_head model=opus" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "size:S with Review PASS and unaddressed PASS+NOTES refuses" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: backoff capped at 30s in test" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "size:S with Review PASS and addressed PASS+NOTES merges" merged

so_case "Body" "docs-note.md"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

- Check retry backoff under load" >/dev/null
gh pr comment "$so_pr" --repo example/repo --body "Review: PASS head=$so_head model=opus" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "docs only with Review PASS and unaddressed PASS+NOTES refuses" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: backoff capped at 30s in test" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "docs only with Review PASS and addressed PASS+NOTES merges" merged

# #3236: PASS+NOTES counts only notes under Notes headers, including Notes, none blocking: and Notes, not blocking:.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Verified all checks locally.
- Summary 1
- Summary 2
- Summary 3
- Summary 4

Notes, none blocking:
1. Note one
2. Note two
3. Note three
4. Note four" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with summary + Notes, none blocking: + 4 notes refuses with 4" refused 'PASS+NOTES has 4 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: one
verified safe: two
tracked in #3240" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with 3 of 4 answers still refuses" refused 'PASS+NOTES has 4 note(s), only 3 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: four" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with 4 of 4 answers merges" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Summary sentence.
- Summary bullet

Notes, not blocking:
1. First note
2. Second note" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with Notes, not blocking: counts 2" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: first
verified safe: second" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with Notes, not blocking: merges after 2 answers" merged

so_case "Closes #900"
post_verdict "$so_pr" PASS "$so_head"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_secops author=ctx_author agent=claude model=opus role=secops-finops

Checked billing path.
- Summary bullet

Notes, none blocking:
1. Confirm webhook replay window
2. Confirm currency rounding" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "secops PASS+NOTES with Notes, none blocking: counts 2" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: replay window is 5m
verified safe: rounding uses integer minor units" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "secops PASS+NOTES with Notes header merges after 2 answers" merged

# #3303: PASS+NOTES items already containing inline verified safe: <evidence> or #<issue> count as addressed.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Verified all checks locally.
- Summary bullet 1
- Summary bullet 2

Notes:
1. Retry backoff limit: Verified Safe: bounded to 3 in unit test
2. Error copy wording tracked in #1234
3. Wrapped note check
   verified safe: covered by fixture" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with all Notes items inline-addressed merges with zero later comments" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Verified locally.
- Summary bullet

Notes:
1. Retry backoff limit (verified safe: bounded to 3 in unit test)
2. Follow up on error copy wording" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with 1 inline-addressed and 1 unaddressed note refuses with 1" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: copy matches spec" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with 1 remaining unaddressed note merges after 1 later comment" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Notes:
1. Confirm retry limit
2. Confirm error wording" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with 2 unaddressed notes and 0 later comments still refuses" refused 'PASS+NOTES has 2 note(s), only 0 addressed'

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Notes:
- Empty evidence: verified safe:   " >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES with bare inline verified safe: without evidence still refuses" refused 'PASS+NOTES has 1 note(s), only 0 addressed'

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

- Retry limit: verified safe: bounded to 3 in unit test
- Error wording tracked in #1234" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES fallback lines all inline-addressed merge with zero later comments" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

- Retry limit: verified safe: bounded to 3 in unit test
- Follow up on error wording" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES fallback with 1 inline-addressed and 1 unaddressed line refuses with 1" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "tracked in #1235" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "PASS+NOTES fallback merges after 1 later comment for remaining line" merged

# #3333: PASS+NOTES section ends at plain unindented evidence labels after a blank line, and Note:/Note (...): counts as one note.
# Shape 1: Notes, none blocking: with 3 bullets followed by a plain Unchecked paths block with 3 path bullets.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus
Command: bash script/tests/sample.test.sh

Verified diff against acceptance criteria.
- Ran local script tests (12 pass, 0 fail)

Notes, none blocking:
- Confirm timeout constant matches config default
- Confirm warning copy when cache dir is missing
- Confirm cleanup runs on early exit

Unchecked paths from the Checks comment, run on this host (37 pass, 0 fail):
- script/alpha.sh
- script/beta.sh
- script/gamma.sh" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "shape 1: Notes, none blocking: + Unchecked paths block counts 3 notes" refused 'PASS+NOTES has 3 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: timeout matches default
verified safe: warning copy checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "shape 1: 2 of 3 answers still refuses the unanswered note" refused 'PASS+NOTES has 3 note(s), only 2 addressed'
gh pr comment "$so_pr" --repo example/repo --body "tracked in #3350" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "shape 1: merges once all 3 notes are addressed" merged

# Shape 2: evidence bullets then one Note (not from this PR, does not hold it): line with wrapped continuation.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus
Command: bash script/tests/sample.test.sh

Checked locally:
- Ran sample.test.sh (10 pass, 0 fail)
- Verified refusal output on bad input
- Checked clean exit path

Note (not from this PR, does not hold it): unrelated warning in helper test
observed during first run, already present on main." >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "shape 2: evidence bullets + wrapped Note (...): line counts 1 note" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: unrelated warning tracked on main" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "shape 2: merges once the single Note line is addressed" merged

# Failure path: a note placed after an Unchecked paths block under a second Notes: header is still counted.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Notes, none blocking:
- Confirm timeout constant matches config default
- Confirm cleanup runs on early exit

Unchecked paths from the Checks comment, run on this host (12 pass, 0 fail):
- script/alpha.sh
- script/beta.sh

Notes:
- Follow up on retry metric name" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "second Notes: header after Unchecked paths block is still counted (3 notes)" refused 'PASS+NOTES has 3 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: timeout checked
verified safe: cleanup checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "second Notes: header note refuses when only first section is addressed" refused 'PASS+NOTES has 3 note(s), only 2 addressed'
gh pr comment "$so_pr" --repo example/repo --body "tracked in #3351" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "second Notes: header case merges once all 3 notes are addressed" merged

# Remaining four plain unindented section-end labels (Unchecked paths is covered in shape 1).
for end_label in "Checked on this host:" "evidence (local run):" "Command run:" "LIVE CHECK (390x844):"; do
  so_case "Body"
  gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

## Notes
- Confirm retry limit under load

$end_label
- extra bullet 1
- extra bullet 2" >/dev/null
  run_ship --repo example/repo --pr "$so_pr"; so_expect "## Notes ended by '$end_label' counts 1 and refuses unanswered" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
  gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
  run_ship --repo example/repo --pr "$so_pr"; so_expect "## Notes ended by '$end_label' merges after 1 answer" merged
done

# Multiple Note: / Note (...): lines with no notes section count only those lines (with wrapped lines).
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Evidence:
- unit suite green
- lint green

Note: confirm timeout default
wrapped detail for first note

Note (minor): confirm log prefix" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "two Note:/Note (...): lines without notes section count 2" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: timeout default checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "two Note lines refuse when only 1 is addressed" refused 'PASS+NOTES has 2 note(s), only 1 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: log prefix checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "two Note lines merge after both are addressed" merged

# Mixed shape 1 + shape 2: a Note (...): line after an evidence block following ## Notes is still counted (not dropped).
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

## Notes
- Confirm retry limit

Unchecked paths from the Checks comment:
- script/alpha.sh

Note (minor): cleanup is skipped on early exit" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "mixed ## Notes + Unchecked paths + trailing Note (...): counts 2 notes" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "mixed ## Notes + trailing Note refuses when trailing Note is unanswered" refused 'PASS+NOTES has 2 note(s), only 1 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: cleanup runs via trap" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "mixed ## Notes + trailing Note merges once both are addressed" merged

# Bare Note: followed by bullets alongside another Note (...): line counts all bullets plus the second Note.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Checked locally:
- unit suite green

Note:
- confirm first edge
- confirm second edge

Note (minor): confirm third edge" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: with 2 bullets + Note (...): counts 3 notes" refused 'PASS+NOTES has 3 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: first edge checked
verified safe: second edge checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: bullets + Note (...): refuses 2 of 3" refused 'PASS+NOTES has 3 note(s), only 2 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: third edge checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: bullets + Note (...): merges after 3 answers" merged

# #3353: a bare Note: line followed by a blank line and text is still counted when another note exists.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

## Notes
- Confirm retry limit

Unchecked paths from the Checks comment:
- script/alpha.sh

Note:

Cleanup is skipped on early exit
when the trap is overwritten." >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line + paragraph alongside ## Notes counts 2 notes" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line + paragraph refuses 1 of 2" refused 'PASS+NOTES has 2 note(s), only 1 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: cleanup runs via trap" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line + paragraph merges after 2 answers" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

## Notes
- Confirm retry limit

Unchecked paths from the Checks comment:
- script/alpha.sh

Note:

- cleanup is skipped on early exit" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line + bullet alongside ## Notes counts 2 notes" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line + bullet refuses 1 of 2" refused 'PASS+NOTES has 2 note(s), only 1 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: cleanup runs via trap" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line + bullet merges after 2 answers" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Checked locally:
- unit suite green

Note (minor): confirm timeout default

Note:

Confirm log prefix on error." >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line + paragraph alongside Note (...): counts 2 notes" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: timeout default checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line alongside Note (...): refuses 1 of 2" refused 'PASS+NOTES has 2 note(s), only 1 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: log prefix checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: + blank line alongside Note (...): merges after 2 answers" merged

# Negative path: a bare Note: heading with no following text before EOF or the next section heading adds 0 notes.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

## Notes
- Confirm retry limit

Unchecked paths from the Checks comment:
- script/alpha.sh

Note:

" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before EOF adds no false positive (counts 1)" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before EOF merges after 1 answer" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

## Notes
- Confirm retry limit

Unchecked paths from the Checks comment:
- script/alpha.sh

Note:

## Evidence
- ran local checks" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before ## Evidence heading adds no false positive (counts 1)" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before ## Evidence heading merges after 1 answer" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Checked locally:
- unit suite green

Note:

Notes:
- Confirm retry limit" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before Notes: header adds no false positive (counts 1)" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before Notes: header merges after 1 answer" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

## Notes
- Confirm retry limit

Unchecked paths from the Checks comment:
- script/alpha.sh

Note:

Checked locally:
- ran local checks" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before Checked locally: label adds no false positive (counts 1)" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: retry limit bounded to 3" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before Checked locally: label merges after 1 answer" merged

# #3581: a bare Note: followed by a fenced code block (with or without a blank line) counts as a note alongside another note.
so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Note: first

Note:
\`\`\`sh
echo check-exit-code
\`\`\`" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "Note: first + bare Note: with code block (no blank line) counts 2 notes" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: first note checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "Note: first + bare Note: with code block refuses while second note has no answer" refused 'PASS+NOTES has 2 note(s), only 1 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: code note checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "Note: first + bare Note: with code block merges after both answers" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Note: first

Note:

\`\`\`sh
echo check-exit-code
\`\`\`" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "Note: first + bare Note: + blank line + code block counts 2 notes" refused 'PASS+NOTES has 2 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: first note checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "Note: first + bare Note: + blank line + code block refuses while second note has no answer" refused 'PASS+NOTES has 2 note(s), only 1 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: code note checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "Note: first + bare Note: + blank line + code block merges after both answers" merged

so_case "Body"
gh pr comment "$so_pr" --repo example/repo --body "Verdict: PASS+NOTES head=$so_head verifier=ctx_verifier author=ctx_author agent=claude model=opus

Note: first

Note:

## Evidence
\`\`\`sh
echo local-run
\`\`\`" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before ## Evidence heading and code block adds no false positive (counts 1)" refused 'PASS+NOTES has 1 note(s), only 0 addressed'
gh pr comment "$so_pr" --repo example/repo --body "verified safe: first note checked" >/dev/null
run_ship --repo example/repo --pr "$so_pr"; so_expect "bare Note: before ## Evidence heading and code block merges after 1 answer" merged

# #3331: low_risk_fast_ship lane accepts copy-only and docs-only PRs with Checks: PASS + cross-family Review: PASS,
# logs the fast-ship reason to SHIP_AUDIT_LOG, and fails closed on high-risk paths, same-family reviews, or missing Checks: PASS.
lr_audit="$MF_DIR/ship-audit-3331.log"
lr_n=33310
lr_case() { # <files_json> <builder> <review_line> <checks_pass 1|0> <issue_size S|M> <expect ship|refuse> <label> [want_text]
  local fl=$1 builder=$2 rev=$3 has_checks=$4 sz=$5 expect=$6 label=$7 want=${8:-} h n issue_n
  lr_n=$((lr_n + 1)); n=$lr_n; issue_n=$((33400 + lr_n - 33310))
  printf 'plain issue\n' > "$so_dir/issue-$issue_n.txt"
  printf 'size:%s\n' "$sz" > "$so_dir/issue-$issue_n.labels"
  mf_pr_add "$n" "feat-lr-$n" "$(printf 'Closes #%s\nBuilder: agent=%s model=%s\n\n## Verification\n$ true\nexit 0\n' "$issue_n" "${builder%%/*}" "${builder#*/}")" "$(jq -r '.[0].filename' <<<"$fl")"
  jq --argjson f "$fl" '.files = $f' "$MF_GH_DIR/pr-$n.json" > "$MF_GH_DIR/pr-$n.tmp" && mv "$MF_GH_DIR/pr-$n.tmp" "$MF_GH_DIR/pr-$n.json"
  h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$n.json"); set_checks "$n" "$green_checks"
  [ "$has_checks" != 1 ] || gh pr comment "$n" --repo example/repo --body "Checks: PASS head=$h main=$h" >/dev/null
  [ -z "$rev" ] || gh pr comment "$n" --repo example/repo --body "${rev//@HEAD@/$h}" >/dev/null
  : > "$MF_GH_LOG"; rm -f "$lr_audit"
  SHIP_OUT=$(SHIP_AUDIT_LOG="$lr_audit" bash "$here/ship.sh" --repo example/repo --pr "$n" 2>&1); SHIP_RC=$?
  if [ "$expect" = ship ]; then
    if [ "$SHIP_RC" -eq 0 ] && grep -q "pr merge $n" "$MF_GH_LOG" && grep -Fq "${want:-low_risk_fast_ship}" <<<"$SHIP_OUT" \
      && [ -f "$lr_audit" ] && grep -Fq "pr=$n " "$lr_audit" && grep -Fq "low_risk_fast_ship" "$lr_audit"; then
      ok "$label"
    else
      bad "$label" "rc=$SHIP_RC out=$SHIP_OUT audit=$(cat "$lr_audit" 2>/dev/null || echo missing)"
    fi
  elif [ "$SHIP_RC" -ne 0 ] && grep -Fq "$want" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
    ok "$label"
  else
    bad "$label" "rc=$SHIP_RC out=$SHIP_OUT"
  fi
}

lr_case '[{"filename":"web/src/locales/zh-TW/common.json","additions":3,"deletions":1}]' \
  antigravity/gemini-helium-high "Review: PASS head=@HEAD@ model=opus" 1 M ship \
  "low_risk_fast_ship lands i18n copy-only PR on Checks: PASS + cross-family Review: PASS and writes audit log" \
  "low_risk_fast_ship (i18n copy-only"
lr_case '[{"filename":"docs/guide.md","additions":10,"deletions":2},{"filename":"changelog.d/3331-note.md","additions":1,"deletions":0}]' \
  antigravity/gemini-helium-high "Review: PASS head=@HEAD@ model=opus" 1 M ship \
  "low_risk_fast_ship lands docs-only PR on Checks: PASS + cross-family Review: PASS and writes audit log" \
  "low_risk_fast_ship (docs-only"
lr_case '[{"filename":"web/src/locales/en.json","additions":2,"deletions":1}]' \
  claude/sonnet "Review: PASS head=@HEAD@ model=opus" 1 M refuse \
  "low_risk_fast_ship rejects same-family Review: PASS on locales copy PR" \
  "missing Verdict comment"
lr_case '[{"filename":"web/src/locales/en.json","additions":2,"deletions":1}]' \
  antigravity/gemini-helium-high "Review: PASS head=@HEAD@ model=opus" 0 M refuse \
  "low_risk_fast_ship rejects locales copy PR without Checks: PASS receipt" \
  "missing Verdict comment"
lr_case '[{"filename":"web/src/locales/en/sign-in.json","additions":2,"deletions":1}]' \
  antigravity/gemini-helium-high "Review: PASS head=@HEAD@ model=opus" 1 M refuse \
  "low_risk_fast_ship rejects size:M locale sign-in.json" \
  "missing Verdict comment"
lr_case '[{"filename":"web/src/locales/en/invoices.json","additions":2,"deletions":1}]' \
  antigravity/gemini-helium-high "Review: PASS head=@HEAD@ model=opus" 1 M refuse \
  "low_risk_fast_ship rejects size:M locale invoices.json" \
  "missing Verdict comment"
for hr_path in src/lib/auth/session.ts src/lib/authService.ts src/app/sign-in/page.tsx \
    src/lib/signIn.ts src/lib/multitenant/scope.ts src/lib/payments/charge.ts \
    src/lib/refunds/process.ts src/lib/invoices/create.ts src/lib/processRefund.ts \
    src/lib/sessions/store.ts src/lib/tokens/verify.ts src/lib/tenants/isolation.ts \
    web/src/locales/en/invoices.json web/src/locales/en/refunds.json \
    web/src/app/api/orders/route.ts prisma/schema.prisma deploy/prod.sh; do
  lr_case "$(jq -nc --arg p "$hr_path" '[{"filename":"web/src/locales/en.json","additions":1,"deletions":0},{"filename":$p,"additions":2,"deletions":1}]')" \
    antigravity/gemini-helium-high "Review: PASS head=@HEAD@ model=opus" 1 S refuse \
    "high-risk path $hr_path in size:S PR still requires Verdict: PASS" \
    "missing Verdict comment"
done

# Fail-closed check: if fleet-watch.py raises inside low_risk_high_risk_path, size:S must not ship without Verdict.
fo_script=$(mktemp -d)
for entry in "$here"/*; do
  base_entry=$(basename "$entry")
  [ "$base_entry" != "tests" ] || continue
  [ "$base_entry" != "fleet-watch.py" ] && [ "$base_entry" != "ship.sh" ] && ln -s "$entry" "$fo_script/$base_entry"
done
cp "$here/ship.sh" "$fo_script/ship.sh"
cp "$here/fleet-watch.py" "$fo_script/fleet-watch.py"
printf '\ndef low_risk_high_risk_path(path):\n    raise RuntimeError("boom")\n' >> "$fo_script/fleet-watch.py"
lr_n=$((lr_n + 1)); fo_n=$lr_n; fo_issue=$((33400 + lr_n - 33310))
printf 'plain issue\n' > "$so_dir/issue-$fo_issue.txt"
printf 'size:S\n' > "$so_dir/issue-$fo_issue.labels"
mf_pr_add "$fo_n" "feat-lr-$fo_n" "$(printf 'Closes #%s\nBuilder: agent=antigravity model=gemini-helium-high\n\n## Verification\n$ true\nexit 0\n' "$fo_issue")" "web/src/app/page.tsx"
jq '.files = [{"filename":"web/src/app/page.tsx","additions":2,"deletions":1}]' "$MF_GH_DIR/pr-$fo_n.json" > "$MF_GH_DIR/pr-$fo_n.tmp" && mv "$MF_GH_DIR/pr-$fo_n.tmp" "$MF_GH_DIR/pr-$fo_n.json"
fo_h=$(jq -r .headRefOid "$MF_GH_DIR/pr-$fo_n.json"); set_checks "$fo_n" "$green_checks"
gh pr comment "$fo_n" --repo example/repo --body "Checks: PASS head=$fo_h main=$fo_h" >/dev/null
gh pr comment "$fo_n" --repo example/repo --body "Review: PASS head=$fo_h model=opus" >/dev/null
: > "$MF_GH_LOG"
SHIP_OUT=$(SHIP_AUDIT_LOG="$lr_audit" bash "$fo_script/ship.sh" --repo example/repo --pr "$fo_n" 2>&1); SHIP_RC=$?
if [ "$SHIP_RC" -ne 0 ] && grep -Fq "missing Verdict comment" <<<"$SHIP_OUT" && ! grep -q "pr merge" "$MF_GH_LOG"; then
  ok "size:S path check fails closed when low_risk_high_risk_path raises"
else
  bad "size:S path check fails closed when low_risk_high_risk_path raises" "rc=$SHIP_RC out=$SHIP_OUT"
fi
rm -rf "$fo_script"

rm -rf "$so_dir"
echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
