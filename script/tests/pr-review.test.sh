#!/usr/bin/env bash
# Tests script/pr-review.sh with fake gh and claude on the PATH.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
echo '{}' > "$tmp/fleet-watch-config.json"
export FLEET_WATCH_CONFIG="$tmp/fleet-watch-config.json"
unset PR_REVIEW_REMOTE_HOSTS
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
cat > "$tmp/gh" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/calls"
case "$1" in
  repo)
    echo "fake/o"
    ;;
  pr)
    case "$2" in
      list)
        [ -f "$FAKE/pr-list.json" ] && cat "$FAKE/pr-list.json" || echo "[]"
        ;;
      view)
        case "$*" in
          *comments*) [ -f "$FAKE/issue-comments.json" ] && cat "$FAKE/issue-comments.json" || echo "[]" ;;
          *"--json headRefOid,headRefName,state,title,body,labels,closingIssuesReferences,commits"*)
            if [ -f "$FAKE/pr-body" ]; then
              body_val=$(cat "$FAKE/pr-body")
            else
              body_val=$(printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=claude model=sonnet\n')
            fi
            labels_val='[]'
            [ "${FAKE_LABEL_STRONG:-}" = 1 ] && labels_val=$(jq -c '. + [{name:"review-strong"}]' <<<"$labels_val")
            [ "${FAKE_LABEL_STRONG:-}" = L ] && labels_val=$(jq -c '. + [{name:"size:L"}]' <<<"$labels_val")
            [ "${FAKE_LABEL_REDESIGN:-}" = 1 ] && labels_val=$(jq -c '. + [{name:"needs-redesign"}]' <<<"$labels_val")
            [ "${FAKE_LABEL_P0:-}" = 1 ] && labels_val=$(jq -c '. + [{name:"P0"}]' <<<"$labels_val")
            jq -nc \
              --arg oid "$FAKE_HEAD" \
              --arg ref "${FAKE_HEAD_REF:-feat-x}" \
              --arg state "${FAKE_PR_STATE:-OPEN}" \
              --arg title "${FAKE_PR_TITLE:-t}" \
              --arg body "$body_val" \
              --argjson labels "$labels_val" \
              '{headRefOid:$oid,headRefName:$ref,state:$state,title:$title,body:$body,labels:$labels,closingIssuesReferences:[{number:41}],commits:[]}'
            ;;
          *closingIssuesReferences*) echo 41 ;;
          *"--json title,body"*) if [ -f "$FAKE/pr-body" ]; then jq -Rs '{title: "t", body: .}' "$FAKE/pr-body"; else echo "{}"; fi ;;
          *"--json title"*) echo "${FAKE_PR_TITLE:-t}" ;;
          *"--json body"*)
            if [ -f "$FAKE/pr-body" ]; then cat "$FAKE/pr-body"; else
              printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=claude model=sonnet\n'
            fi
            ;;
          *headRefOid*)
            if [[ "$*" == *state* ]]; then
              printf '{"headRefOid":"%s","headRefName":"%s","state":"%s"}' "$FAKE_HEAD" "${FAKE_HEAD_REF:-feat-x}" "${FAKE_PR_STATE:-OPEN}"
            else
              echo "$FAKE_HEAD"
            fi
            ;;
          *labels*)
            if [ "${FAKE_LABEL_STRONG:-}" = 1 ]; then echo review-strong; fi
            if [ "${FAKE_LABEL_STRONG:-}" = L ]; then echo size:L; fi
            if [ "${FAKE_LABEL_REDESIGN:-}" = 1 ]; then echo needs-redesign; fi
            if [ "${FAKE_LABEL_P0:-}" = 1 ]; then echo P0; fi
            ;;
          *) echo "{}" ;;
        esac
        ;;
      diff)
        case "$*" in
          *name-only*) cat "$FAKE/files" ;;
          *) [ -f "$FAKE/diff-patch" ] && cat "$FAKE/diff-patch" || echo "diff" ;;
        esac
        ;;
      comment) cp "${@: -1}" "$FAKE/posted" ;;
      edit) [ -z "${FAKE_EDIT_FAIL:-}" ] || { echo "could not add label: 'needs-redesign' not found" >&2; exit 1; } ;;
    esac
    ;;
  issue)
    case "$*" in
      # #2525: the size:M backend check reads labels and body as one JSON object.
      *"--json labels,body"* | *"--json number,title,body"*) if [ -f "$FAKE/issue-json" ]; then cat "$FAKE/issue-json"; else echo "issue $3 asks for a refund button"; fi ;;
      *--jq*labels*|*labels*--jq*) if [ -n "${FAKE_ISSUE_LARGE:-}" ]; then echo size:L; elif [ -n "${FAKE_ISSUE_P0:-}" ]; then echo P0; else echo P2; fi ;;
      *) echo "issue $3 asks for a refund button" ;;
    esac
    ;;
  api)
    if [[ "$*" == *"/statuses/"* ]]; then
      [ -z "${FAKE_STATUS_FAIL:-}" ] || exit 1
      echo "$*" >> "$FAKE/status-calls"
    elif [[ "$2" == "user" ]]; then
      # gh applies --jq to API output; pr-review uses `gh api user --jq .login` with GITHUB_ACTOR fallback.
      if [ -n "${FAKE_USER_FAIL:-}" ]; then
        exit 1
      fi
      case "$*" in
        *--jq*) printf '%s\n' "${FAKE_LOGIN:-reviewer}" ;;
        *) echo "{\"login\":\"${FAKE_LOGIN:-reviewer}\"}" ;;
      esac
    elif [[ "$*" == *"/issues/"*"/comments"* ]]; then
      [ -f "$FAKE/issue-comments.json" ] && cat "$FAKE/issue-comments.json" || echo "[]"
    elif [[ "$*" == *"/contents/.agents/head-checks.conf"* && -n "${FAKE_CONF_ERR:-}" ]]; then
      echo "$FAKE_CONF_ERR" >&2
      exit 1
    elif [[ "$*" == *"/compare/"* ]]; then
      # #2559: the fix round compare call: --jq .status first, then the diff.
      echo "$*" >> "$FAKE/compare-calls"
      [ -z "${FAKE_COMPARE_FAIL:-}" ] || exit 1
      case "$*" in
        *--jq*) echo "${FAKE_COMPARE_STATUS:-ahead}" ;;
        *) printf 'diff --git a/web/src/a.ts b/web/src/a.ts\nINCR-DIFF-MARK\n' ;;
      esac
    elif [[ "$*" == *"/pulls/"*"/files"* && -f "$FAKE/files-json" ]]; then
      # #2858: line counts make the diff size known, so a small PR can take the sparse checkout.
      cat "$FAKE/files-json"
    elif [[ "$*" == *"/pulls/"*"/files"* ]]; then
      {
        [ -f "$FAKE/files" ] && cat "$FAKE/files"
        [ -f "$FAKE/files-api-lines" ] && cat "$FAKE/files-api-lines"
      } | jq -Rsc 'split("\n") | map(select(length > 0) | {filename:.})'
    else
      tar -czf - -T /dev/null
    fi
    ;;
esac
F
cat > "$tmp/claude" <<'F'
#!/usr/bin/env bash
if [ "${1:-}" = "auth" ] && [ "${2:-}" = "status" ]; then
  echo "auth-status" >> "$FAKE/claude-auth-calls"
  if [ -n "${FAKE_CLAUDE_AUTH_FAIL:-}" ]; then
    echo '{"loggedIn":false}'
    exit 1
  fi
  echo '{"loggedIn":true}'
  exit 0
fi
echo "$*" > "$FAKE/claude-args"
printf '%s' "${CLAUDE_CODE_OAUTH_TOKEN:-}" > "$FAKE/claude-seen-token"
if [ -n "${FAKE_CHECK_STDIN_DEVNULL:-}" ]; then
  python3 -c 'import os; s=os.fstat(0); n=os.stat("/dev/null"); raise SystemExit(0 if (s.st_dev, s.st_ino) == (n.st_dev, n.st_ino) else 1)' \
    && echo "devnull" > "$FAKE/claude-stdin" || echo "not-devnull" > "$FAKE/claude-stdin"
fi
model=""
prev=""
for arg in "$@"; do [ "$prev" != --model ] || model=$arg; prev=$arg; done
echo "$model" >> "$FAKE/claude-models"
# #2529: the models named in FAKE_CLAUDE_SLOW hang past the wall timeout (a child sleep, as a real CLI would).
case " ${FAKE_CLAUDE_SLOW:-} " in *" $model "*) sleep 300 & wait; exit 0 ;; esac
# #2499: the models named in FAKE_CLAUDE_FAILS are refused: no verdict line, non-zero exit.
case " ${FAKE_CLAUDE_FAILS:-} " in *" $model "*) echo "refused: $model" >&2; exit 1 ;; esac
if [ -n "${FAKE_CLAUDE_NOT_LOGGED_IN:-}" ]; then
  printf 'Not logged in · Please run /login\n'
  exit "${FAKE_CLAUDE_NOT_LOGGED_IN_RC:-1}"
fi
if [ -n "${FAKE_CLAUDE_KEYCHAIN_ERR:-}" ]; then
  printf 'SecKeychainCopySettings: User interaction is not allowed.\n' >&2
  exit 1
fi
# #1841: another run posts its Review on this head while this one is still reviewing.
[ -z "${FAKE_RACE_COMMENTS:-}" ] || cp "$FAKE_RACE_COMMENTS" "$FAKE/issue-comments.json"
cat issues.json > "$FAKE/seen-issues"
# #2559: keep the fix round files; the work folder is gone after the run.
[ ! -f prior-fails.md ] || cp prior-fails.md "$FAKE/seen-prior-fails"
[ ! -f incr.patch ] || cp incr.patch "$FAKE/seen-incr"
if [ -n "${FAKE_DUAL_DISAGREE:-}" ]; then
  n=$( (wc -l < "$FAKE/claude-invocations") 2>/dev/null | tr -d ' ' ) || true
  n=${n:-0}
  if [ "$n" -eq 0 ]; then
    cat "$FAKE/answer"
  elif [ -f "$FAKE/answer2" ]; then
    cat "$FAKE/answer2"
  else
    cat "$FAKE/answer"
  fi
  echo 1 >> "$FAKE/claude-invocations"
  exit 0
fi
echo 1 >> "$FAKE/claude-invocations"
cat "$FAKE/answer"
F
cat > "$tmp/git" <<'F'
#!/usr/bin/env bash
# Fake verbatim patch-id for tests; optional FAKE_PATCH_ID overrides stdin hash.
if [ "$1" = "patch-id" ] && [ "${2:-}" = "--verbatim" ]; then
  cat >/dev/null  # drain pipe from gh pr diff (avoid SIGPIPE 141)
  if [ -n "${FAKE_PATCH_ID:-}" ]; then
    echo "${FAKE_PATCH_ID} 0000000000000000000000000000000000000000"
    exit 0
  fi
fi
exec /usr/bin/git "$@"
F
cat > "$tmp/review-usage-gate" <<'F'
#!/usr/bin/env bash
# The usage-gate pick --json contract (#2533): {"selected": {provider, model, cli_args}} or a null selected, exit 3.
echo "$*" > "$FAKE/gate-args"
echo "$*" >> "$FAKE/gate-log"
none() { echo '{"selected": null}'; exit 3; }
say() { # <provider:model>
  local p=${1%%:*} m=${1#*:} effort=""
  [ "$p" != claude ] || [ "$role" != reviewer_strong ] || effort=high
  jq -nc --arg p "$p" --arg m "$m" --arg e "$effort" \
    '{selected: {provider: $p, model: $m, cli_args: ((if $p == "grok" then ["-m", $m] else ["--model", $m] end) + (if $e != "" then ["--effort", $e] else [] end))}}'
  exit 0
}
role=""; failed=" "; prev=""
for arg in "$@"; do
  [ "$prev" != --role ] || role=$arg
  [ "$prev" != --failed ] || failed+="$arg "
  prev=$arg
done
# #2525: no room once Grok is avoided, so pr-review.sh picks again without avoiding it.
case "$*" in *"--avoid-provider grok"*) [ -z "${FAKE_GATE_ONLY_GROK:-}" ] || none ;; esac
# #2534: FAKE_GATE_CROSS_EMPTY=1: no candidate of another family than the builder has room.
case "$*" in *"--avoid-family"*) [ -z "${FAKE_GATE_CROSS_EMPTY:-}" ] || none ;; esac
# #2559: FAKE_GATE_SEQ lists agent:model picks; each --failed in the call moves one entry on.
if [ -n "${FAKE_GATE_SEQ:-}" ]; then
  n=$(grep -o -- '--failed' <<<"$*" | wc -l | tr -d ' ')
  read -r -a seq <<<"$FAKE_GATE_SEQ"
  [ "$n" -lt "${#seq[@]}" ] || none
  say "${seq[$n]}"
fi
# The role's chain, first pair not named --failed. FAKE_GATE_AGENT and FAKE_GATE_MODEL pin one pair for any role.
if [ -n "${FAKE_GATE_AGENT:-}${FAKE_GATE_MODEL:-}" ]; then
  chain="${FAKE_GATE_AGENT:-claude}:${FAKE_GATE_MODEL:-sonnet}"
elif [ "$role" = reviewer_strong ]; then
  chain=${FAKE_GATE_STRONG:-claude:fable claude:opus}
else
  chain=claude:sonnet
fi
for pair in $chain; do
  case "$failed" in *" $pair "*) continue ;; esac
  say "$pair"
done
none
F
chmod +x "$tmp/review-usage-gate"
chmod +x "$tmp/gh" "$tmp/claude" "$tmp/git"

# REST issue comments: unedited (created_at == updated_at), in time order.
issue_comments_set() {
  local login=${FAKE_LOGIN:-reviewer}
  local dest=$tmp/issue-comments.json
  : >"$tmp/ic-lines.ndjson"
  local i=0
  for body in "$@"; do
    i=$((i + 1))
    ts=$(printf '2026-01-01T00:%02d:00Z' "$i")
    jq -nc --arg login "$login" --arg body "$body" --arg ts "$ts" --argjson id "$i" \
      '{id: $id, user: {login: $login}, body: $body, created_at: $ts, updated_at: $ts}' \
      >>"$tmp/ic-lines.ndjson"
  done
  if [ ! -s "$tmp/ic-lines.ndjson" ]; then
    echo '[]' >"$dest"
    return
  fi
  jq -s '.' "$tmp/ic-lines.ndjson" >"$dest"
}
# Changes the comments issue_comments_set wrote with one jq filter.
ic_edit() {
  jq "$1" "$tmp/issue-comments.json" >"$tmp/ic-edited"
  mv "$tmp/ic-edited" "$tmp/issue-comments.json"
}

run() {
  run_pr 7
}
run_pr() {
  local pr_num=$1 rc=0
  rm -f "$tmp/posted" "$tmp/calls" "$tmp/claude-args" "$tmp/status-calls" "$tmp/claude-invocations" "$tmp/gate-args" "$tmp/gate-log" "$tmp/claude-models"
  rm -f "$tmp/seen-prior-fails" "$tmp/seen-incr" "$tmp/compare-calls" "$tmp/run-err"
  local pr_head=${PR_HEAD:-$sha}
  # Capture stderr synchronously so callers reading $tmp/run-err or redirecting stderr never race an async tee (#2749).
  # Isolate host OAuth credentials so ~/.claude/headless-oauth.env or an exported token never leaks into tests (#3447).
  env -u CLAUDE_CODE_OAUTH_TOKEN \
    CLAUDE_HEADLESS_OAUTH_ENV="$tmp/no-headless-oauth.env" \
    FAKE="$tmp" FAKE_HEAD=${FAKE_HEAD:-${HEAD_NOW:-$pr_head}} PATH="$tmp:$PATH" \
    GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-fake/o}" \
    REVIEW_USAGE_GATE="$tmp/review-usage-gate" \
    AUTHOR_FAMILY="${AUTHOR_FAMILY:-claude}" \
    REVIEW_POST_STATUS="${REVIEW_POST_STATUS:-}" \
    FAKE_PATCH_ID="${FAKE_PATCH_ID:-}" \
    FAKE_DUAL_DISAGREE="${FAKE_DUAL_DISAGREE:-}" \
    FAKE_PR_STATE="${FAKE_PR_STATE:-}" \
    FAKE_HEAD_REF="${FAKE_HEAD_REF:-}" \
    bash "$root/script/pr-review.sh" "$pr_num" "$pr_head" >/dev/null 2>"$tmp/run-err" || rc=$?
  cat "$tmp/run-err" >&2
  return "$rc"
}
fail() { echo "FAIL: $1"; exit 1; }
err_has() { grep -q -- "$1" "$tmp/run-err"; }

# The cases run as parts at the same time (#2868), each in its own copy of the fakes ($tmp), so no part sees
# another's files. Inside a part the cases stay in order. The runner is at the end of this file.
short_prompt() { # the prompt text has its own cases in part_gate; bash 3.2 needs 6 seconds a run to read the real one
  echo "Review PR {{PR}}." > "$tmp/short-prompt.txt"
  export REVIEW_PROMPT_FILE="$tmp/short-prompt.txt"
}

part_gate() {
issue_comments_set
echo web/src/a.ts > "$tmp/files"

printf 'Review: PASS\nLooks right.\n' > "$tmp/answer"
run
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "PASS is posted with the head and model"
grep -q -- 'pick --role reviewer --json' "$tmp/gate-args" || fail "usage gate picks the reviewer role as JSON"
grep -q -- '--avoid-family claude' "$tmp/gate-args" || fail "usage gate picks cross-family reviewer"

# Prompt lists the three questions and says style is never a FAIL
grep -q 'Does the diff meet each acceptance line' "$tmp/claude-args" || fail "prompt names acceptance question"
grep -q 'Is there a real bug' "$tmp/claude-args" || fail "prompt names bug question"
grep -q 'Would the new test go red without the fix' "$tmp/claude-args" || fail "prompt names test question"
grep -qi 'style.*never a FAIL' "$tmp/claude-args" || fail "prompt says style is never a FAIL"
grep -qi 'every defect' "$tmp/claude-args" || fail "prompt says to name every defect"
grep -qi 'customer-visible' "$tmp/claude-args" || fail "prompt names customer-visible failure first"
grep -qi 'changelog' "$tmp/claude-args" || fail "prompt says changelog-only claims are notes not FAIL alone"
# #2559: the blocker rubric, the Notes heading and the Class line.
for phrase in 'data loss or corruption' 'a security or permission hole' 'a main user flow that breaks' \
  'an acceptance line that is not met' 'a failed write (create, update, delete, payment)' "'Notes:' heading" \
  "'Class: mechanical'" "'Class: repeat'" "'Class: design'" 'When unsure, design.' \
  "'Class: lazy-test'" 'unit test of a pure helper' 'mocks away the screen' 'empty or invalid state' \
  'collapses distinct failure causes' 'except blocker kind (6)' \
  'silent spec overwrite' 'shared design token' 'superseded baseline' \
  'is not an unmet acceptance line or blocker kind (6), (7) or (8)' \
  'a broad theme, cleanup or refactor approval is not owner sign-off' \
  'careless ripple' 'duplicate producer' 'two normal user actions that write the same table are never kind (8)' \
  'dropped source field' 'unmigrated consumer' 'even when the broken file is untouched' \
  'friction alone is never a FAIL' \
  'When unsure whether data or money can be lost, FAIL.' 'A note must never hide a blocker.'; do
  grep -Fq -- "$phrase" "$tmp/claude-args" || fail "prompt names: $phrase"
done
[ -s "$root/script/review-prompt.txt" ] || fail "script/review-prompt.txt exists and is non-empty"
while IFS= read -r prompt_line || [ -n "$prompt_line" ]; do
  [ -n "$prompt_line" ] || continue
  grep -Fq -- "$prompt_line" "$tmp/claude-args" || fail "prompt contains review-prompt.txt with PR number substituted"
done < <(sed 's/{{PR}}/7/g' "$root/script/review-prompt.txt")
! grep -Fq '{{PR}}' "$tmp/claude-args" || fail "prompt substitutes {{PR}}"

# Missing or empty review-prompt.txt fails closed with a one-line reason
rm -f "$tmp/posted" "$tmp/claude-args"
mkdir -p "$tmp/no-prompt-script/lib"
cp "$root/script/pr-review.sh" "$root/script/pr-body-gate.py" "$root/script/check-pr-body-issues.sh" "$tmp/no-prompt-script/"
cp "$root/script/lib/money-paths.sh" "$tmp/no-prompt-script/lib/"
if FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" GITHUB_REPOSITORY="fake/o" \
  REVIEW_USAGE_GATE="$tmp/review-usage-gate" AUTHOR_FAMILY="claude" \
  bash "$tmp/no-prompt-script/pr-review.sh" 7 "$sha" >"$tmp/missing-prompt.out" 2>&1; then
  fail "missing review-prompt.txt must exit non-zero"
fi
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "missing review-prompt.txt fails closed before invoking agent or posting"
[ -s "$tmp/missing-prompt.out" ] && [ "$(wc -l <"$tmp/missing-prompt.out" | tr -d ' ')" -eq 1 ] \
  || fail "missing review-prompt.txt prints a one-line reason"

: > "$tmp/no-prompt-script/review-prompt.txt"
if FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" GITHUB_REPOSITORY="fake/o" \
  REVIEW_USAGE_GATE="$tmp/review-usage-gate" AUTHOR_FAMILY="claude" \
  bash "$tmp/no-prompt-script/pr-review.sh" 7 "$sha" >"$tmp/empty-prompt.out" 2>&1; then
  fail "empty review-prompt.txt must exit non-zero"
fi
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "empty review-prompt.txt fails closed before invoking agent or posting"
[ -s "$tmp/empty-prompt.out" ] && [ "$(wc -l <"$tmp/empty-prompt.out" | tr -d ' ')" -eq 1 ] \
  || fail "empty review-prompt.txt prints a one-line reason"
short_prompt
run

grep -q 'issue 41 asks for a refund button' "$tmp/seen-issues" || fail "the reviewer gets the linked issue text"

issue_comments_set "Review: PASS head=$sha model=sonnet patch=dummy"
run
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "a reviewed head is skipped"

# FAIL at current head: settled; no second review
issue_comments_set "Review: FAIL head=$sha model=sonnet"
run
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "FAIL at current head settles without agent or new comment"

# Verdict PASS at this head: settled (newest line wins); no second review
issue_comments_set "Verdict: PASS head=$sha verifier=ctx_v author=ctx_a agent=grok model=grok-5"
run
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "Verdict PASS at current head settles without agent or new comment"

# #1930: a Verdict or Review first line with no head=<40 hex> is ignored, it must not break the reduce
issue_comments_set "Verdict: FAIL (note)" "Review: PASS head=$sha model=sonnet patch=dummy"
rm -f "$tmp/posted" "$tmp/claude-args"
run
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "a headless Verdict comment is ignored and a later PASS at the head still settles"
issue_comments_set "Review: FAIL (note)"
rm -f "$tmp/posted" "$tmp/claude-args"
run
[ -e "$tmp/claude-args" ] || fail "a headless Review comment alone does not settle the head"

# #1841: a Review another run posted on this head while this run reviewed: this result is dropped
issue_comments_set "Review: FAIL head=$sha model=gemini-4-neon-high"
cp "$tmp/issue-comments.json" "$tmp/race-comments.json"
issue_comments_set
printf 'Review: FAIL\nBroken.\n' > "$tmp/answer"
FAKE_RACE_COMMENTS="$tmp/race-comments.json" run
[ -e "$tmp/claude-args" ] || fail "the race case runs the reviewer"
[ ! -e "$tmp/posted" ] || fail "a head reviewed by another run meanwhile gets no second Review"
issue_comments_set "Review: FAIL head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb model=x"
cp "$tmp/issue-comments.json" "$tmp/race-comments.json"
issue_comments_set
FAKE_RACE_COMMENTS="$tmp/race-comments.json" run
grep -q "^Review: FAIL head=$sha" "$tmp/posted" || fail "a Review on another head does not drop this result"
printf 'Review: PASS\nLooks right.\n' > "$tmp/answer"

issue_comments_set
HEAD_NOW=bbbb run
[ ! -e "$tmp/claude-args" ] || fail "a stale head is skipped"

sed -i.bak '2i\
[ -z "${FAKE_GH_DOWN:-}" ] || exit 1
' "$tmp/gh"
# #1480 / #2741: a PR body that fails pr-body-gate stops the review before any agent runs and posts one deduplicated comment per head SHA.
printf '## Summary\nNo self-check here.\n' > "$tmp/pr-body"
if run >"$tmp/selfcheck.out" 2>&1; then fail "a body without ## Self-check must fail the review run"; fi
[ ! -e "$tmp/claude-args" ] || fail "a failing body runs no review agent"
[ -e "$tmp/posted" ] || fail "a failing body posts a PR body gate failure comment"
! grep -qE '^(Review|Verdict): ' "$tmp/posted" || fail "a failing body posts no Review or Verdict comment"
grep -qxF "PR body gate: FAIL head=$sha" <(head -n 1 "$tmp/posted") || fail "body-gate comment keys line 1 by head SHA: $(head -n 1 "$tmp/posted")"
grep -qF "## Self-check" "$tmp/posted" || fail "body-gate comment names the missing ## Self-check section"
grep -qF "PR body fails pr-body-gate:" "$tmp/selfcheck.out" || fail "failing body prints an actionable stderr message"
# #2741: deduplication on the same head SHA (case-insensitive, ignoring trailing CR) posts no second comment.
upper_sha=$(printf '%s' "$sha" | tr '[:lower:]' '[:upper:]')
issue_comments_set "$(printf 'PR body gate: FAIL head=%s\r\nPR body fails pr-body-gate: earlier' "$upper_sha")"
if run >"$tmp/selfcheck-dup.out" 2>&1; then fail "a duplicate body-gate failure must still exit non-zero"; fi
[ ! -e "$tmp/posted" ] || fail "a second failure on the same head SHA posts no duplicate comment"
[ ! -e "$tmp/claude-args" ] || fail "a duplicate body-gate failure runs no review agent"
grep -qF "PR body fails pr-body-gate:" "$tmp/selfcheck-dup.out" || fail "deduplicated failure still emits the actionable stderr message"
# #2741: a new head SHA with a still-failing body posts a fresh comment keyed by the new head SHA.
new_sha=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
if PR_HEAD=$new_sha run >"$tmp/selfcheck-new.out" 2>&1; then fail "a new head with a failing body must exit non-zero"; fi
[ -e "$tmp/posted" ] || fail "a new head SHA with a failing body posts a new comment"
grep -qxF "PR body gate: FAIL head=$new_sha" <(head -n 1 "$tmp/posted") || fail "new head comment uses the new head SHA"
issue_comments_set
rm -f "$tmp/pr-body"

# #1882 / #2741: the PR diff goes to pr-body-gate, so a diff that changes a shared function needs a Readers: section
printf 'diff --git a/lib/shared.py b/lib/shared.py\n--- a/lib/shared.py\n+++ b/lib/shared.py\n@@ -1,2 +1,2 @@ def shared(x):\n-    return x\n+    return x + 1\n' > "$tmp/diff-patch"
if run >"$tmp/readers.out" 2>&1; then fail "a shared function change without Readers: must fail the review run"; fi
grep -qF "Readers:" "$tmp/readers.out" || fail "the Readers: refusal names the section"
[ ! -e "$tmp/claude-args" ] || fail "a body without Readers: runs no review agent"
[ -e "$tmp/posted" ] && grep -qxF "PR body gate: FAIL head=$sha" <(head -n 1 "$tmp/posted") && grep -qF "Readers:" "$tmp/posted" \
  || fail "a body without Readers: posts a body-gate comment naming Readers:"
! grep -qE '^(Review|Verdict): ' "$tmp/posted" || fail "a body without Readers: posts no Review or Verdict comment"
rm -f "$tmp/diff-patch"

# #2106 / #2741: a <user>/issue-<N> PR whose body closes another issue is refused at the gate, before any review agent runs.
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #99\nBuilder: agent=claude model=sonnet\n' > "$tmp/pr-body"
if FAKE_HEAD_REF=mingster/issue-41 run >"$tmp/branch-mismatch.out" 2>&1; then
  fail "a mingster/issue-41 PR that closes #99 must fail the review run"
fi
grep -qF 'branch mingster/issue-41 is for issue #41 but the body closes #99' "$tmp/branch-mismatch.out" \
  || fail "the branch refusal names the branch and both issue numbers"
[ ! -e "$tmp/claude-args" ] || fail "a branch mismatch runs no review agent"
[ -e "$tmp/posted" ] && grep -qxF "PR body gate: FAIL head=$sha" <(head -n 1 "$tmp/posted") \
  && grep -qF 'branch mingster/issue-41 is for issue #41 but the body closes #99' "$tmp/posted" \
  || fail "a branch mismatch posts a body-gate comment naming the branch and both issues"
rm -f "$tmp/pr-body"
# #2741: a check-pr-body-issues.sh failure also posts a single deduplicated body-gate comment naming the missing title issue.
if FAKE_PR_TITLE='fix: thing (#99)' run >"$tmp/title-miss.out" 2>&1; then
  fail "a title naming #99 missing from the body must fail the review run"
fi
grep -qF '#99' "$tmp/title-miss.out" || fail "the title refusal names #99"
[ ! -e "$tmp/claude-args" ] || fail "a title mismatch runs no review agent"
[ -e "$tmp/posted" ] && grep -qxF "PR body gate: FAIL head=$sha" <(head -n 1 "$tmp/posted") && grep -qF '#99' "$tmp/posted" \
  || fail "a title mismatch posts a body-gate comment naming #99"
issue_comments_set "$(cat "$tmp/posted")"
if FAKE_PR_TITLE='fix: thing (#99)' run >"$tmp/title-miss-dup.out" 2>&1; then
  fail "a repeated title mismatch must still exit non-zero"
fi
[ ! -e "$tmp/posted" ] || fail "a repeated title mismatch on the same head SHA posts no duplicate comment"
issue_comments_set
# A matching Closes #41 passes the branch check, and a non-issue branch is not checked against the number.
issue_comments_set
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_HEAD_REF=mingster/issue-41 run
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" \
  || fail "a mingster/issue-41 PR that closes #41 is reviewed"
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #99\nBuilder: agent=claude model=sonnet\n' > "$tmp/pr-body"
FAKE_HEAD_REF=feat-other run
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" \
  || fail "a non-issue branch is not checked against the issue number in the body"
rm -f "$tmp/pr-body"

if FAKE_GH_DOWN=1 run; then fail "a GitHub failure fails the run"; fi

# #2079 / #2094: outside the target checkout, the head-checks.conf fetch decides the Perf: rule. A 404 means no conf and the run goes on.
issue_comments_set
printf 'Review: PASS\nok\n' > "$tmp/answer"
GITHUB_REPOSITORY=fake/o FAKE_CONF_ERR='gh: Not Found (HTTP 404)' run
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" \
  || fail "a head-checks.conf 404 treats the target as having no conf and still reviews"
# Any other fetch error fails closed: no agent, no review, one reason line naming the file.
if GITHUB_REPOSITORY=fake/o FAKE_CONF_ERR='gh: Internal Server Error (HTTP 500)' run >"$tmp/conf-500.out" 2>&1; then
  fail "a head-checks.conf HTTP 500 must fail the review run"
fi
grep -qF 'cannot read fake/o .agents/head-checks.conf to check the Perf: rule: gh: Internal Server Error (HTTP 500)' "$tmp/conf-500.out" \
  || fail "a head-checks.conf HTTP 500 names the file in the cannot read message"
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "a head-checks.conf HTTP 500 runs no review agent and posts nothing"
if GITHUB_REPOSITORY=fake/o FAKE_CONF_ERR='dial tcp: lookup api.github.com: no such host' run >"$tmp/conf-net.out" 2>&1; then
  fail "a head-checks.conf network failure must fail the review run"
fi
grep -qF 'cannot read fake/o .agents/head-checks.conf to check the Perf: rule: dial tcp' "$tmp/conf-net.out" \
  || fail "a head-checks.conf network failure names the file in the cannot read message"
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "a head-checks.conf network failure runs no review agent and posts nothing"

# gh api user fails (workflow_run token): no GITHUB_ACTOR is fatal; with GITHUB_ACTOR the run proceeds
if GITHUB_ACTOR='' FAKE_USER_FAIL=1 run; then fail "gh api user fail without GITHUB_ACTOR must exit non-zero"; fi
issue_comments_set
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_USER_FAIL=1 GITHUB_ACTOR=reviewer run
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" \
  || fail "GITHUB_ACTOR fallback when gh api user fails"

echo 'I think it is fine' > "$tmp/answer"
rm -f "$tmp/claude-invocations"
if run; then fail "a malformed answer fails the run"; fi
[ ! -e "$tmp/posted" ] || fail "a malformed answer posts nothing"
[ "$(wc -l <"$tmp/claude-invocations" | tr -d ' ')" = 2 ] || fail "a malformed answer is retried once"

printf '**Review: FAIL**\nWrapped finding.\n' > "$tmp/answer"
run
grep -qE "^Review: FAIL head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "a bold verdict line counts"
grep -q '^Wrapped finding\.$' "$tmp/posted" || fail "a bold verdict keeps the findings"
printf '## **Review:** FAIL\nHeading finding.\n' > "$tmp/answer"
run
grep -qE "^Review: FAIL head=$sha " "$tmp/posted" || fail "a heading verdict line counts"

printf 'I read the code.\n\nReview: FAIL\nBroken.\n' > "$tmp/answer"
run
grep -qE "^Review: FAIL head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "a verdict after a preamble still counts"
grep -q '^Broken\.$' "$tmp/posted" || fail "the defects after the verdict are posted"

printf 'Review: FAIL\nFirst finding.\nSecond finding.\n' > "$tmp/answer"
run
grep -q '^First finding\.$' "$tmp/posted" || fail "verdict on line 1 keeps all finding lines"
grep -q '^Second finding\.$' "$tmp/posted" || fail "verdict on line 1 keeps all finding lines"
grep -q 'model=sonnet' "$tmp/posted" || fail "verdict on line 1 still posts header"

printf 'Intro line.\nReview: FAIL\nOnly after verdict.\n' > "$tmp/answer"
run
grep -q '^Only after verdict\.$' "$tmp/posted" || fail "preamble plus verdict keeps only lines after verdict"
! grep -q '^Intro line\.$' "$tmp/posted" || fail "text before verdict must not appear in posted body"

}

part_strong() {
short_prompt
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo src/lib/payment/x.ts > "$tmp/files"
run
grep -q 'model=fable' "$tmp/posted" || fail "money paths use the stronger model"
dual_n=$(wc -l < "$tmp/claude-invocations" 2>/dev/null | tr -d ' ')
dual_n=${dual_n:-0}
[ "$dual_n" -eq 2 ] || fail "money paths run the agent twice (got $dual_n)"

# Strong gate paths without money dual still use fable once
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo .github/workflows/checks.yml > "$tmp/files"
rm -f "$tmp/claude-invocations"
run
grep -q 'model=fable' "$tmp/posted" || fail "workflow paths use fable"
ledger_n=$(wc -l < "$tmp/claude-invocations" 2>/dev/null | tr -d ' ')
ledger_n=${ledger_n:-0}
[ "$ledger_n" -eq 1 ] || fail "workflow strong paths run once (got $ledger_n)"

issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo src/billing/ledger.ts > "$tmp/files"
rm -f "$tmp/claude-invocations"
run
grep -q 'model=fable' "$tmp/posted" || fail "billing paths use fable"
claim1_n=$(wc -l < "$tmp/claude-invocations" 2>/dev/null | tr -d ' ')
claim1_n=${claim1_n:-0}
[ "$claim1_n" -eq 2 ] || fail "billing money paths run twice (got $claim1_n)"

issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo script/secrets-pack.sh > "$tmp/files"
rm -f "$tmp/claude-invocations"
run
grep -q 'model=fable' "$tmp/posted" || fail "secrets paths use fable"
claim2_n=$(wc -l < "$tmp/claude-invocations" 2>/dev/null | tr -d ' ')
claim2_n=${claim2_n:-0}
[ "$claim2_n" -eq 2 ] || fail "secrets money paths run twice (got $claim2_n)"

# Money paths: disagreeing verdicts post FAIL
issue_comments_set
echo src/stripe/webhook.ts > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
printf 'Review: FAIL\nbalance race.\n' > "$tmp/answer2"
unset FAKE_DUAL_DISAGREE
FAKE_DUAL_DISAGREE=1 run
grep -qE "^Review: FAIL head=$sha model=fable" "$tmp/posted" || fail "money disagree posts FAIL"
grep -q 'balance race' "$tmp/posted" || fail "money disagree keeps defect text"
grep -qi 'disagree' "$tmp/posted" || fail "money disagree names the split"

# Non-money: one agent run
issue_comments_set
echo web/src/a.ts > "$tmp/files"
printf 'Review: PASS\n' > "$tmp/answer"
rm -f "$tmp/claude-invocations"
run
nonmoney_n=$(wc -l < "$tmp/claude-invocations" 2>/dev/null | tr -d ' ')
nonmoney_n=${nonmoney_n:-0}
[ "$nonmoney_n" -eq 1 ] || fail "non-money runs the agent once (got $nonmoney_n)"

# review-strong label raises plain PR to fable
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo web/src/a.ts > "$tmp/files"
FAKE_LABEL_STRONG=1 run
grep -q 'model=fable' "$tmp/posted" || fail "review-strong uses the stronger model"

# #2534: a Strong PR asks the gate for reviewer_strong and runs the pick's cli_args as is: the shell names no model.
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo web/src/a.ts > "$tmp/files"
for builder_id in fable claude-fable-5-2-high opus claude-opus-5-5; do
  printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=claude model=%s\n' "$builder_id" > "$tmp/pr-body"
  FAKE_LABEL_STRONG=1 FAKE_GATE_STRONG="claude:sonnet" run
  sed -n 1p "$tmp/gate-log" | grep -q -- '--role reviewer_strong' || fail "a Strong PR picks the reviewer_strong role"
  sed -n 1p "$tmp/gate-log" | grep -q -- "--avoid-model $builder_id" || fail "the picker is told the $builder_id builder model"
  grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "a $builder_id build posts the gate's sonnet pick, never a shell upgrade"
  grep -q -- '--model sonnet --effort high --allowedTools' "$tmp/claude-args" || fail "the reviewer runs the pick's cli_args as is"
done
# No other family has room: one more reviewer_strong pick in the builder's family with the builder's pair --failed.
for builder_id in fable opus; do
  printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=claude model=%s\n' "$builder_id" > "$tmp/pr-body"
  FAKE_LABEL_STRONG=1 FAKE_GATE_CROSS_EMPTY=1 run
  [ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" = 2 ] || fail "a $builder_id build with no cross-family room picks twice"
  sed -n 2p "$tmp/gate-log" | grep -q -- "--failed claude:$builder_id" || fail "the same-family pick marks the $builder_id builder pair --failed"
  sed -n 2p "$tmp/gate-log" | grep -q -- '--avoid-family' && fail "the same-family pick drops --avoid-family"
  grep -q "model=$builder_id" "$tmp/posted" && fail "a $builder_id build is never reviewed by $builder_id"
  grep -q 'same-family-different-model' "$tmp/run-err" || fail "the same-family pick is reported"
done
# #3074: reviewer and reviewer_light also fall back to same-family-different-model when cross-family has no room,
# still forbidding the builder's exact agent:model pair.
cat > "$tmp/agy" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/agy-args"
cat "$FAKE/answer"
F
chmod +x "$tmp/agy"
cat > "$tmp/sf-gate" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-log"
none() { echo '{"selected": null}'; exit 3; }
case "$*" in *"--avoid-family"*) none ;; esac
if [ -n "${FAKE_SF_RETURN:-}" ]; then
  p=${FAKE_SF_RETURN%%:*} m=${FAKE_SF_RETURN#*:}
  jq -nc --arg p "$p" --arg m "$m" '{selected: {provider: $p, model: $m, cli_args: ["--model", $m]}}'
  exit 0
fi
none
F
chmod +x "$tmp/sf-gate"
run_sf() {
  local rc=0
  rm -f "$tmp/posted" "$tmp/gate-log" "$tmp/run-err" "$tmp/agy-args"
  FAKE="$tmp" FAKE_HEAD="$sha" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/sf-gate" AUTHOR_FAMILY=gemini \
    bash "$root/script/pr-review.sh" 7 "$sha" >/dev/null 2>"$tmp/run-err" || rc=$?
  cat "$tmp/run-err" >&2
  return "$rc"
}
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo web/src/a.ts > "$tmp/files"
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=antigravity model=gemini-helium-high\n' > "$tmp/pr-body"
FAKE_SF_RETURN="antigravity:gemini-4-neon-high" run_sf
[ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" = 2 ] || fail "reviewer with no cross-family room picks twice"
sed -n 1p "$tmp/gate-log" | grep -q -- '--role reviewer ' || fail "standard PR picks reviewer role"
sed -n 2p "$tmp/gate-log" | grep -q -- '--failed antigravity:gemini-helium-high' || fail "reviewer fallback marks builder pair --failed"
grep -qE "^Review: PASS head=$sha model=gemini-4-neon-high( patch=[^ ]+)?\$" "$tmp/posted" || fail "reviewer fallback posts gemini-4-neon-high"
grep -q 'same-family-different-model' "$tmp/run-err" || fail "reviewer fallback reports same-family-different-model"

# reviewer_light (skills/demo/SKILL.md PR) with cross-family empty falls back to same-family-different-model.
issue_comments_set
echo skills/demo/SKILL.md > "$tmp/files"
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=antigravity model=gemini-4-neon-high\n' > "$tmp/pr-body"
FAKE_SF_RETURN="antigravity:gemini-helium-high" run_sf
[ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" = 2 ] || fail "reviewer_light with no cross-family room picks twice"
sed -n 1p "$tmp/gate-log" | grep -q -- '--role reviewer_light ' || fail "skill doc PR picks reviewer_light role"
sed -n 2p "$tmp/gate-log" | grep -q -- '--failed antigravity:gemini-4-neon-high' || fail "reviewer_light fallback marks builder pair --failed"
grep -qE "^Review: PASS head=$sha model=gemini-helium-high( patch=[^ ]+)?\$" "$tmp/posted" || fail "reviewer_light fallback posts gemini-helium-high"
grep -q 'same-family-different-model' "$tmp/run-err" || fail "reviewer_light fallback reports same-family-different-model"

# Negative path: even if the gate returns the builder's exact agent:model on fallback, pr-review.sh refuses it.
issue_comments_set
echo web/src/a.ts > "$tmp/files"
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=antigravity model=gemini-helium-high\n' > "$tmp/pr-body"
if FAKE_SF_RETURN="antigravity:gemini-helium-high" run_sf; then
  fail "pr-review.sh must refuse to let builder's exact agent:model review its own PR"
fi
grep -q 'cross-family reviewer unavailable; no cold review' "$tmp/run-err" || fail "expected unavailable message when fallback matches builder pair"
[ ! -e "$tmp/posted" ] || fail "no review posted when fallback matches builder pair"
rm -f "$tmp/pr-body" "$tmp/sf-gate"

# #3121: when reviewer_light yields no non-builder pick even after same-family fallback,
# escalate once to reviewer while still passing --failed builder pair and refusing self-review.
cat > "$tmp/esc-gate" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-log"
none() { echo '{"selected": null}'; exit 3; }
case "$*" in *"--avoid-family"*) none ;; esac
role=""
prev=""
for a in "$@"; do
  [ "$prev" = "--role" ] && role=$a
  prev=$a
done
ret=""
if [ "$role" = "reviewer_light" ]; then
  ret=${FAKE_ESC_LIGHT:-}
elif [ "$role" = "reviewer" ]; then
  ret=${FAKE_ESC_REVIEWER:-}
fi
if [ -n "$ret" ]; then
  p=${ret%%:*} m=${ret#*:}
  jq -nc --arg p "$p" --arg m "$m" '{selected: {provider: $p, model: $m, cli_args: ["--model", $m]}}'
  exit 0
fi
none
F
chmod +x "$tmp/esc-gate"
run_esc() {
  local rc=0
  rm -f "$tmp/posted" "$tmp/gate-log" "$tmp/run-err" "$tmp/agy-args"
  FAKE="$tmp" FAKE_HEAD="$sha" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/esc-gate" AUTHOR_FAMILY=gemini \
    bash "$root/script/pr-review.sh" 7 "$sha" >/dev/null 2>"$tmp/run-err" || rc=$?
  cat "$tmp/run-err" >&2
  return "$rc"
}
issue_comments_set
echo skills/demo/SKILL.md > "$tmp/files"
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=antigravity model=gemini-helium-high\n' > "$tmp/pr-body"

# Positive path: reviewer_light returns only builder's pair (refused), escalates to reviewer which returns neon-high.
FAKE_ESC_LIGHT="antigravity:gemini-helium-high" FAKE_ESC_REVIEWER="antigravity:gemini-4-neon-high" run_esc
[ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" = 3 ] || fail "reviewer_light escalation should invoke gate 3 times"
sed -n 1p "$tmp/gate-log" | grep -q -- '--role reviewer_light ' || fail "call 1 uses reviewer_light role"
sed -n 1p "$tmp/gate-log" | grep -q -- '--avoid-family' || fail "call 1 requests cross-family"
sed -n 2p "$tmp/gate-log" | grep -q -- '--role reviewer_light ' || fail "call 2 retries reviewer_light fallback"
sed -n 2p "$tmp/gate-log" | grep -q -- '--failed antigravity:gemini-helium-high' || fail "call 2 marks builder pair --failed"
sed -n 3p "$tmp/gate-log" | grep -q -- '--role reviewer ' || fail "call 3 escalates to reviewer role"
sed -n 3p "$tmp/gate-log" | grep -q -- '--failed antigravity:gemini-helium-high' || fail "call 3 still marks builder pair --failed"
grep -qE "^Review: PASS head=$sha model=gemini-4-neon-high( patch=[^ ]+)?\$" "$tmp/posted" || fail "escalated reviewer posts gemini-4-neon-high"
grep -q 'escalating to reviewer' "$tmp/run-err" || fail "escalation logs message to stderr"

# Negative path (self-review): reviewer also returns only builder's pair -> refused with no_reviewer.
issue_comments_set
if FAKE_ESC_LIGHT="antigravity:gemini-helium-high" FAKE_ESC_REVIEWER="antigravity:gemini-helium-high" run_esc; then
  fail "escalated reviewer must still refuse builder's exact agent:model pair"
fi
[ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" = 3 ] || fail "negative escalation invokes gate 3 times"
grep -q 'cross-family reviewer unavailable; no cold review' "$tmp/run-err" || fail "negative escalation prints unavailable message"
grep -q 'result=no_reviewer' "$tmp/run-err" || fail "negative escalation records result=no_reviewer"
[ ! -e "$tmp/posted" ] || fail "no review posted when escalated reviewer matches builder pair"

# Negative path (no candidate): both reviewer_light and reviewer return empty -> exits non-zero with no_reviewer.
issue_comments_set
if FAKE_ESC_LIGHT="" FAKE_ESC_REVIEWER="" run_esc; then
  fail "escalation with no eligible reviewer must fail"
fi
[ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" = 3 ] || fail "empty escalation invokes gate 3 times"
grep -q 'result=no_reviewer' "$tmp/run-err" || fail "empty escalation records result=no_reviewer"
[ ! -e "$tmp/posted" ] || fail "no review posted when no reviewer exists"

# #3125: escalated reviewer probes remote cross-family hosts before local same-family fallback,
# and still refuses a remote self-review pick matching builder_agent:builder_model.
cat > "$tmp/esc-remote-gate" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-log"
none() { echo '{"selected": null}'; exit 3; }
role="" host="" prev=""
for a in "$@"; do
  [ "$prev" = "--role" ] && role=$a
  [ "$prev" = "--host" ] && host=$a
  prev=$a
done
if [ -n "$host" ]; then
  if [ "$role" = "reviewer" ] && [ -n "${FAKE_ESC_REMOTE:-}" ]; then
    p=${FAKE_ESC_REMOTE%%:*} m=${FAKE_ESC_REMOTE#*:}
    jq -nc --arg p "$p" --arg m "$m" '{selected: {provider: $p, model: $m, verdict: "allowed", headroom: 80.0, cli_args: ["--model", $m]}}'
    exit 0
  fi
  none
fi
case "$*" in *"--avoid-family"*) none ;; esac
ret=""
if [ "$role" = "reviewer_light" ]; then
  ret=${FAKE_ESC_LIGHT:-}
elif [ "$role" = "reviewer" ]; then
  ret=${FAKE_ESC_REVIEWER:-}
fi
if [ -n "$ret" ]; then
  p=${ret%%:*} m=${ret#*:}
  jq -nc --arg p "$p" --arg m "$m" '{selected: {provider: $p, model: $m, cli_args: ["--model", $m]}}'
  exit 0
fi
none
F
cat > "$tmp/esc-remote-ssh" <<'F'
#!/usr/bin/env bash
echo "$5" >> "$FAKE/ssh-hosts"
cat >/dev/null
printf 'Review: PASS\nRemote escalated ok.\n'
F
chmod +x "$tmp/esc-remote-gate" "$tmp/esc-remote-ssh"
run_esc_remote() {
  local rc=0
  rm -f "$tmp/posted" "$tmp/gate-log" "$tmp/ssh-hosts" "$tmp/run-err" "$tmp/agy-args"
  FAKE="$tmp" FAKE_HEAD="$sha" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/esc-remote-gate" \
    PR_REVIEW_SSH="$tmp/esc-remote-ssh" \
    PR_REVIEW_REMOTE_HOSTS=remotea \
    AUTHOR_FAMILY=gemini \
    bash "$root/script/pr-review.sh" 7 "$sha" >/dev/null 2>"$tmp/run-err" || rc=$?
  cat "$tmp/run-err" >&2
  return "$rc"
}
issue_comments_set
FAKE_ESC_LIGHT="antigravity:gemini-helium-high" FAKE_ESC_REMOTE="claude:sonnet" FAKE_ESC_REVIEWER="antigravity:gemini-4-neon-high" run_esc_remote
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "remotea " ] || fail "escalated reviewer should route to remotea (got $(cat "$tmp/ssh-hosts" 2>/dev/null || true))"
grep -qE -- '--role reviewer --json --host remotea (--no-ui )?--avoid-family gemini --avoid-model gemini-helium-high' "$tmp/gate-log" \
  || fail "escalated reviewer should probe remotea with cross-family flags"
grep -qE -- '--role reviewer --json (--no-ui )?--failed antigravity:gemini-helium-high' "$tmp/gate-log" \
  && fail "remote cross-family hit on escalated reviewer must skip local same-family fallback"
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "remote escalated reviewer posts sonnet"
grep -q 'escalating to reviewer on remote host remotea' "$tmp/run-err" || fail "remote escalation logs host to stderr"

# Negative path: remote escalated reviewer returning builder's exact agent:model is refused before SSH.
issue_comments_set
if FAKE_ESC_LIGHT="antigravity:gemini-helium-high" FAKE_ESC_REMOTE="antigravity:gemini-helium-high" FAKE_ESC_REVIEWER="antigravity:gemini-helium-high" run_esc_remote; then
  fail "remote escalated reviewer must refuse builder's exact agent:model pair"
fi
[ ! -e "$tmp/ssh-hosts" ] || fail "refused remote self-review must not invoke ssh"
[ ! -e "$tmp/posted" ] || fail "refused remote self-review must post nothing"
grep -q 'cross-family reviewer unavailable; no cold review' "$tmp/run-err" || fail "refused remote self-review prints unavailable message"
grep -q 'result=no_reviewer' "$tmp/run-err" || fail "refused remote self-review records result=no_reviewer"

# #3125: REVIEW_ROLE is restored after escalation during a prefer_pair walk so a cold_review retry still probes reviewer_light.
h_prev=1111111111111111111111111111111111111111
cat > "$tmp/esc-agy" <<'F'
#!/usr/bin/env bash
model="" prev=""
for a in "$@"; do [ "$prev" != --model ] || model=$a; prev=$a; done
echo "$model" >> "$FAKE/agy-models"
if [ "$model" = "gemini-3.8-flash" ]; then
  : > "$FAKE/flash-failed"
  echo "flash failed" >&2
  exit 1
fi
printf 'Review: PASS\nRetry ok.\n'
F
cat > "$tmp/esc-restore-gate" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-log"
none() { echo '{"selected": null}'; exit 3; }
role="" prev=""
for a in "$@"; do [ "$prev" != --role ] || role=$a; prev=$a; done
case "$*" in *"--avoid-family"*) none ;; esac
if [ "$role" = "reviewer_light" ]; then
  case "$*" in
    *"--failed antigravity:gemini-3.8-flash"*)
      if [ -f "$FAKE/flash-failed" ]; then
        jq -nc '{selected: {provider: "antigravity", model: "gemini-3.8-pro", cli_args: ["--model", "gemini-3.8-pro"]}}'
        exit 0
      fi
      none
      ;;
  esac
  jq -nc '{selected: {provider: "antigravity", model: "gemini-3.8-flash", cli_args: ["--model", "gemini-3.8-flash"]}}'
  exit 0
fi
none
F
cp "$tmp/agy" "$tmp/agy.bak"
mv "$tmp/esc-agy" "$tmp/agy"
chmod +x "$tmp/agy" "$tmp/esc-restore-gate"
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst defect' "$h_prev")"
rm -f "$tmp/posted" "$tmp/gate-log" "$tmp/run-err" "$tmp/agy-models" "$tmp/flash-failed"
FAKE="$tmp" FAKE_HEAD="$sha" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
  REVIEW_USAGE_GATE="$tmp/esc-restore-gate" AUTHOR_FAMILY=gemini \
  bash "$root/script/pr-review.sh" 7 "$sha" >/dev/null 2>"$tmp/run-err" || { cat "$tmp/run-err" >&2; fail "prefer_pair escalation must restore REVIEW_ROLE for cold_review retry"; }
grep -qE "^Review: PASS head=$sha model=gemini-3.8-pro( patch=[^ ]+)?\$" "$tmp/posted" \
  || fail "cold_review retry after prefer_pair escalation must still find reviewer_light candidate gemini-3.8-pro"
[ "$(tr '\n' ' ' < "$tmp/agy-models")" = "gemini-3.8-flash gemini-3.8-pro " ] \
  || fail "expected flash then pro retry (got $(cat "$tmp/agy-models" 2>/dev/null || true))"
grep -qE -- '--role reviewer --json (--no-ui )?--failed antigravity:gemini-helium-high --failed antigravity:gemini-3.8-flash' "$tmp/gate-log" \
  || fail "prefer_pair walk must have escalated to reviewer"
# The final retry call after flash failed must start with --role reviewer_light, not leaked --role reviewer.
tail -n 1 "$tmp/gate-log" | grep -q -- '--role reviewer_light ' \
  || fail "final cold_review retry must query reviewer_light (got: $(tail -n 1 "$tmp/gate-log"))"
mv "$tmp/agy.bak" "$tmp/agy"
rm -f "$tmp/pr-body" "$tmp/esc-gate" "$tmp/esc-remote-gate" "$tmp/esc-remote-ssh" "$tmp/esc-restore-gate" "$tmp/agy" "$tmp/agy-models" "$tmp/flash-failed" "$tmp/ssh-hosts"

}

part_backend() {
short_prompt
# #2525: a size:M pure backend PR gets a Strong reviewer (Fable for a Sonnet build), skips Grok and never carries a PASS.
# UI, money, auth, schema, protected and *.database.test.* paths, and an issue that is not size:M or asks for design
# review, keep the normal reviewer. Same refused paths as script/tests/test_fleet_watch_2525.py REFUSED_PATHS.
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo '{"labels":[{"name":"size:M"},{"name":"P2"}],"body":"## Task\nParse it.\n"}' > "$tmp/issue-json"
printf 'src/lib/parse.ts\nsrc/lib/parse.test.ts\n' > "$tmp/files"
# An Antigravity build: the gate offers Strong Claude Fable, another family, which qualifies.
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=antigravity model=gemini-4-neon-high\n' > "$tmp/pr-body"
FAKE_GATE_AGENT=claude FAKE_GATE_MODEL=fable run
grep -qE "^Review: PASS head=$sha model=fable( patch=[^ ]+)?\$" "$tmp/posted" || fail "an Antigravity size:M backend build gets the Strong fable reviewer"
sed -n 1p "$tmp/gate-log" | grep -q -- '--avoid-provider grok' || fail "a size:M backend PR skips the Grok reviewer"
grep -q 'keeps its qa verifier' "$tmp/run-err" && fail "a Strong cross-family pick is not reported as keeping the qa verifier"
FAKE_GATE_AGENT=claude FAKE_GATE_MODEL=sonnet run
grep -q 'reviewer claude/sonnet is not a Strong reviewer' "$tmp/run-err" || fail "a non-Strong model is reported as keeping the qa verifier"
# Only the same-family Claude fallback has room: it reviews on the Strong model and says the PR keeps its qa verifier.
rm -f "$tmp/pr-body"
run
grep -qE "^Review: PASS head=$sha model=fable( patch=[^ ]+)?\$" "$tmp/posted" || fail "a size:M backend PR gets the Strong Claude model on the same-family fallback"
grep -q 'reviewer claude/fable is not a Strong reviewer of another family' "$tmp/run-err" || fail "the same-family fallback is reported as keeping the qa verifier"
FAKE_GATE_ONLY_GROK=1 run
[ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" = 2 ] || fail "with no room besides Grok the pick runs again"
sed -n 2p "$tmp/gate-log" | grep -q -- '--avoid-provider' && fail "the second pick avoids no provider"
issue_comments_set "Review: PASS head=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb model=fable patch=same"
FAKE_PATCH_ID=same run
grep -q 'model=carried' "$tmp/posted" && fail "a size:M backend PR never carries a PASS (model=carried is not Strong)"
grep -qE "^Review: PASS head=$sha model=fable" "$tmp/posted" || fail "a size:M backend PR is reviewed again at the new head"
# A non-Strong (or same-family Strong) PASS already at this head does not settle it: the Strong cross-family review runs.
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=antigravity model=gemini-4-neon-high\n' > "$tmp/pr-body"
for prior in sonnet haiku gemini-4-neon-high; do
  issue_comments_set "Review: PASS head=$sha model=$prior patch=same"
  FAKE_GATE_AGENT=claude FAKE_GATE_MODEL=fable run
  grep -qE "^Review: PASS head=$sha model=fable( patch=[^ ]+)?\$" "$tmp/posted" \
    || fail "a size:M backend head with only a model=$prior PASS gets the Strong cross-family review"
done
# A Strong cross-family PASS, a FAIL, or a qa Verdict at this head still settles it.
for prior in "Review: PASS head=$sha model=fable" "Review: FAIL head=$sha model=sonnet" "Verdict: PASS head=$sha verifier=ctx_v author=ctx_a agent=grok model=grok-5"; do
  issue_comments_set "$prior"
  FAKE_GATE_AGENT=claude FAKE_GATE_MODEL=fable run
  [ ! -f "$tmp/posted" ] || fail "a size:M backend head with '$prior' is already reviewed"
done
# Off the lane (a UI path), any PASS at this head still settles it.
printf 'src/lib/parse.ts\nsrc/app/page.ts\n' > "$tmp/files"
issue_comments_set "Review: PASS head=$sha model=sonnet"
run
[ ! -f "$tmp/posted" ] || fail "a non-lane head with a sonnet PASS is already reviewed"
printf 'src/lib/parse.ts\nsrc/lib/parse.test.ts\n' > "$tmp/files"
rm -f "$tmp/pr-body"
issue_comments_set
for refused in src/app/page.ts src/components/Button.ts web/src/view.tsx web/styles/site.css ios/App/main.swift \
    android/app/Main.java src/locales/en.json src/lib/payments/charge.ts src/lib/auth/session.ts prisma/schema.prisma \
    prisma/migrations/1/migration.sql .claude/settings.json .agents/skills/x/run.sh script/lib/money-paths.sh \
    script/lib/protected-paths.sh src/lib/order.database.test.ts; do
  printf 'src/lib/parse.ts\n%s\n' "$refused" > "$tmp/files"
  run
  grep -q -- '--avoid-provider grok' "$tmp/gate-args" && fail "$refused keeps the normal reviewer"
  case "$refused" in
    src/lib/payments/*|src/lib/auth/*|prisma/*|.claude/*|script/lib/*) ;; # other Strong rules already pick fable here
    *) grep -q 'model=sonnet' "$tmp/posted" || fail "$refused keeps the sonnet reviewer" ;;
  esac
done
printf 'src/lib/parse.ts\n' > "$tmp/files"
for issue_json in '{"labels":[{"name":"P2"}],"body":"x"}' '{"labels":[{"name":"size:M"},{"name":"design:review"}],"body":"x"}' \
    '{"labels":[{"name":"size:M"}],"body":"Simulator: yes\n"}'; do
  echo "$issue_json" > "$tmp/issue-json"
  run
  grep -q 'model=sonnet' "$tmp/posted" || fail "issue $issue_json keeps the sonnet reviewer"
done
rm -f "$tmp/issue-json"
echo web/src/a.ts > "$tmp/files"

}

part_fallback() {
short_prompt
# #2534: a Strong reviewer that refuses (no verdict, non-zero) is marked --failed and the gate picks the next one
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo web/src/a.ts > "$tmp/files"
if ! FAKE_LABEL_STRONG=1 FAKE_CLAUDE_FAILS=fable run; then fail "a refused Fable Strong reviewer falls to the gate's next pick"; fi
grep -qE "^Review: PASS head=$sha model=opus( patch=[^ ]+)?\$" "$tmp/posted" || fail "the next pick posts model=opus"
[ "$(tr '\n' ' ' < "$tmp/claude-models")" = "fable opus " ] || fail "the refusal runs fable, then opus"
sed -n 1p "$tmp/gate-log" | grep -q -- '--failed' && fail "the first pick marks nothing failed"
sed -n 2p "$tmp/gate-log" | grep -q -- '--failed claude:fable' || fail "the second pick marks claude:fable --failed"
grep -q -- '--skip-model' "$tmp/gate-log" && fail "no shell model skip"

# Every reviewer_strong candidate refuses: non-zero, nothing posted, each runs once, no loop
if FAKE_LABEL_STRONG=1 FAKE_CLAUDE_FAILS="fable opus" run 2>/dev/null; then fail "every candidate refused fails the review"; fi
[ ! -e "$tmp/posted" ] || fail "every candidate refused posts no Review"
[ "$(tr '\n' ' ' < "$tmp/claude-models")" = "fable opus " ] || fail "each refused candidate runs once"
sed -n 3p "$tmp/gate-log" | grep -q -- '--failed claude:fable --failed claude:opus' || fail "the last pick names both failed pairs"
err_has 'no other reviewer to fall back to' || fail "no candidate left is reported"

# An Opus build with no cross-family room is never reviewed by Opus after Fable refuses
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=claude model=claude-opus-5-5\n' > "$tmp/pr-body"
if FAKE_LABEL_STRONG=1 FAKE_GATE_CROSS_EMPTY=1 FAKE_GATE_STRONG="claude:fable claude:claude-opus-5-5" FAKE_CLAUDE_FAILS=fable run 2>/dev/null; then
  fail "an Opus build gets no Opus review after Fable refuses"
fi
[ "$(tr '\n' ' ' < "$tmp/claude-models")" = "fable " ] || fail "an Opus builder is never reviewed by its own model after a Fable refusal"
rm -f "$tmp/pr-body"

# A gate that names a pair that already failed ends the review: no loop
if FAKE_GATE_SEQ="claude:sonnet claude:sonnet" FAKE_CLAUDE_FAILS=sonnet run 2>/dev/null; then fail "a repeated failed pair fails the review"; fi
[ "$(tr '\n' ' ' < "$tmp/claude-models")" = "sonnet " ] || fail "a repeated failed pair runs once"
err_has 'named claude sonnet again' || fail "the repeated pair is reported"

# #2534: a Strong reviewer that hits the wall timeout is marked --failed the same way; its provider stays eligible
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo web/src/a.ts > "$tmp/files"
if ! PR_REVIEW_WALL_TIMEOUT_SEC=2 FAKE_LABEL_STRONG=1 FAKE_CLAUDE_SLOW=fable run 2>"$tmp/err"; then cat "$tmp/err"; fail "a timed-out Fable Strong reviewer falls to the next pick"; fi
grep -qE "^Review: PASS head=$sha model=opus( patch=[^ ]+)?\$" "$tmp/posted" || fail "the timeout fallback posts model=opus"
[ "$(tr '\n' ' ' < "$tmp/claude-models")" = "fable opus " ] || fail "the timeout fallback runs fable, then opus"
sed -n 2p "$tmp/gate-log" | grep -q -- '--failed claude:fable' || fail "the pick after a Fable timeout marks claude:fable --failed"
sed -n 2p "$tmp/gate-log" | grep -q -- '--avoid-provider' && fail "the pick after a Fable timeout keeps the claude provider"

# Fable and Opus both time out: non-zero, nothing posted, each runs once
start=$SECONDS
if PR_REVIEW_WALL_TIMEOUT_SEC=2 FAKE_LABEL_STRONG=1 FAKE_CLAUDE_SLOW="fable opus" run 2>/dev/null; then fail "every candidate timed out fails the review"; fi
[ $((SECONDS - start)) -lt 30 ] || fail "two timeouts end without hanging"
[ ! -e "$tmp/posted" ] || fail "every candidate timed out posts no Review"
[ "$(tr '\n' ' ' < "$tmp/claude-models")" = "fable opus " ] || fail "each timed-out candidate runs once"

# A timeout then a refusal: both traverse --failed
if PR_REVIEW_WALL_TIMEOUT_SEC=2 FAKE_LABEL_STRONG=1 FAKE_CLAUDE_SLOW=fable FAKE_CLAUDE_FAILS=opus run 2>/dev/null; then fail "a timeout then a refusal fails the review"; fi
sed -n 3p "$tmp/gate-log" | grep -q -- '--failed claude:fable --failed claude:opus' || fail "a timeout and a refusal are both marked --failed"

# A gate that already picked Fable or Opus runs as picked
for gate_model in claude-opus-5-5 claude-fable-5-2; do
  issue_comments_set
  FAKE_LABEL_STRONG=1 FAKE_GATE_MODEL=$gate_model run
  grep -q "model=$gate_model" "$tmp/posted" || fail "a Strong review keeps the gate's $gate_model"
done

# The real gate with fake readings: --failed claude:opus steps reviewer_strong to Fable (#3216)
mkdir -p "$tmp/real-state" "$tmp/real-bin"
for cli in agy grok orca security curl; do printf '#!/bin/sh\nexit 1\n' > "$tmp/real-bin/$cli"; chmod +x "$tmp/real-bin/$cli"; done
now=$(date +%s)
printf '{"seven_day":{"used_percentage":10,"resets_at":%s},"_written_at":%s}' "$((now + 86400))" "$now" > "$tmp/real-state/claude-rate-limits.json"
py=$(python3 -c 'import sys; print(sys.executable)')
jq 'del(.pauses)' "$root/script/usage-gate.config.json" > "$tmp/real-state/usage-gate.config.json"
jq '.pauses = [{"provider":"claude/fable","until":"2099-01-01","reason":"test fable pause"},{"provider":"antigravity","until":"2099-01-01","reason":"test agy pause"},{"provider":"grok","until":"2099-01-01","reason":"test grok pause"}]' \
  "$root/script/usage-gate.config.json" > "$tmp/real-state/usage-gate.fable-paused.json"
cp "$tmp/review-usage-gate" "$tmp/review-usage-gate.fake"
cat > "$tmp/review-usage-gate" <<F
#!/usr/bin/env bash
set -o pipefail
echo "\$*" >> "$tmp/gate-log"
HOME="$tmp" PATH="$tmp/real-bin:\$PATH" USAGE_GATE_STATE="$tmp/real-state" USAGE_GATE_ORCA=false \\
  USAGE_GATE_CONFIG="\${REAL_GATE_CONFIG:-$tmp/real-state/usage-gate.config.json}" \\
  USAGE_GATE_FLEET_PAUSES=/nonexistent USAGE_GATE_RUNTIME_PAUSES=/nonexistent \\
  HOST_TELEMETRY_FILE=/nonexistent \\
  USAGE_GATE_PRESETS="$root/.orca/presets.json" FLEET_PULL_CONFIG=/nonexistent \\
  "$py" "$root/script/usage-gate.py" "\$@" | tee -a "$tmp/real-picks"
F
issue_comments_set
rm -f "$tmp/real-picks"
if ! AUTHOR_FAMILY=gemini FAKE_LABEL_STRONG=1 FAKE_CLAUDE_FAILS=opus run; then fail "the real gate's second pick reaches Fable"; fi
grep -q "model=fable" "$tmp/posted" || fail "the real gate fallback posts model=fable"
sed -n 2p "$tmp/gate-log" | grep -q -- '--role reviewer_strong .*--failed claude:opus' || fail "the real gate is told claude:opus failed"
[ "$(jq -r '.selected.model' "$tmp/real-picks" | tr '\n' ' ')" = "opus fable " ] || fail "the real gate picks opus, then fable"
grep -q -- '--model fable --effort high --allowedTools' "$tmp/claude-args" || fail "the real gate's cli_args reach claude as is"

# Negative path (#3216): when Opus fails and fallback providers are blocked, fail closed without picking paused fable or grok
issue_comments_set
rm -f "$tmp/real-picks" "$tmp/posted"
if AUTHOR_FAMILY=gemini FAKE_LABEL_STRONG=1 FAKE_CLAUDE_FAILS=opus REAL_GATE_CONFIG="$tmp/real-state/usage-gate.fable-paused.json" run 2>/dev/null; then
  fail "the real gate fails closed when Opus fails and fallback providers are blocked"
fi
[ ! -e "$tmp/posted" ] || fail "fail-closed real gate posts no Review"
[ "$(jq -r '.selected // empty | "\(.provider):\(.model)"' "$tmp/real-picks" | tr '\n' ' ')" = "claude:opus " ] || fail "fail-closed real gate never selects paused fable or grok"
mv "$tmp/review-usage-gate.fake" "$tmp/review-usage-gate"

# #1396: size:L on the PR or on its closing issue raises the Review like review-strong
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
echo web/src/a.ts > "$tmp/files"
FAKE_LABEL_STRONG=L run
grep -q 'model=fable' "$tmp/posted" || fail "size:L on the PR uses the stronger model"
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
FAKE_ISSUE_LARGE=1 run
grep -q 'model=fable' "$tmp/posted" || fail "size:L on the closing issue uses the stronger model"
grep -q 'issue view 41 .*labels' "$tmp/calls" || fail "size:L check reads the closing issue labels"
issue_comments_set
printf 'Review: PASS\n' > "$tmp/answer"
run
grep -q 'model=fable' "$tmp/posted" && fail "a plain PR without size:L stays on the default model"

echo web/src/a.ts > "$tmp/files"
printf 'Review: FAIL\nBroken.\n' > "$tmp/answer"
issue_comments_set "$(printf 'Review: FAIL head=%040d model=sonnet\n' 1)" "$(printf 'Review: FAIL head=%040d model=sonnet\n' 2)"
run
grep -q 'edit' "$tmp/calls" && grep -q 'needs-redesign' "$tmp/calls" || fail "two failed Verdicts add the redesign label"
grep -q 'Redesign due' "$tmp/posted" || fail "two failed Verdicts post the redesign message"
grep -q 'fleet-watch closes this PR after 10 minutes unless a guard holds it.' "$tmp/posted" || fail "redesign message names fleet-watch 10-minute guarded auto-close"
! grep -q 'The coordinator closes this PR' "$tmp/posted" || fail "redesign message drops old coordinator-closes wording"

# A failing label add must not stop the Review comment
rm -f "$tmp/posted"
issue_comments_set "$(printf 'Review: FAIL head=%040d model=sonnet\n' 1)" "$(printf 'Review: FAIL head=%040d model=sonnet\n' 2)"
FAKE_EDIT_FAIL=1 run
grep -qE "^Review: FAIL head=$sha" "$tmp/posted" || fail "label add failure still posts the Review"
grep -q 'Redesign due' "$tmp/posted" || fail "label add failure still posts the redesign message"

# one earlier FAIL plus this one is two failed rounds
rm -f "$tmp/calls" "$tmp/posted"
issue_comments_set "$(printf 'Review: FAIL head=%040d model=sonnet\n' 1)"
run
grep -q 'needs-redesign' "$tmp/calls" || fail "second failed round adds the redesign label"
rm -f "$tmp/calls" "$tmp/posted"
issue_comments_set
run
if grep -qE 'needs-(elon|redesign)' "$tmp/calls"; then fail "first failed round gets no label"; fi
if grep -q 'Redesign due' "$tmp/posted"; then fail "first failed round gets no redesign message"; fi

}

part_rounds() {
short_prompt
# #2559: Class line 2, the cap, the refusal and the fix round.
h1=1111111111111111111111111111111111111111
h2=2222222222222222222222222222222222222222
h3=3333333333333333333333333333333333333333
hN=4444444444444444444444444444444444444444
echo web/src/a.ts > "$tmp/files"
line2() { sed -n 2p "$tmp/posted"; }
# A first FAIL: line 2 is the script's Class line, the reviewer's own Class line is dropped, no label.
issue_comments_set
printf 'Review: FAIL\nClass: mechanical\nBroken in web/src/a.ts.\n' > "$tmp/answer"
run
[ "$(line2)" = "Class: mechanical agent=claude" ] || fail "first FAIL posts its stated class on line 2: $(line2)"
[ "$(grep -c 'Class:' "$tmp/posted")" -eq 1 ] || fail "the reviewer's own Class line is dropped from the posted body"
! grep -q 'needs-redesign' "$tmp/calls" || fail "first FAIL adds no label"
! grep -q 'Redesign due' "$tmp/posted" || fail "first FAIL posts no Redesign due"
printf 'Review: FAIL\nBroken in web/src/a.ts.\n' > "$tmp/answer"
run
[ "$(line2)" = "Class: design agent=claude" ] || fail "a FAIL with no class records design: $(line2)"

# #2855: lazy-test is its own class, bare or in markdown; a word that is not a class still records design.
for stated in 'Class: lazy-test' '**Class: lazy-test**' '- Class: `lazy-test`'; do
  printf 'Review: FAIL\n%s\nOnly a helper test covers the sign-in button.\n' "$stated" > "$tmp/answer"
  run
  [ "$(line2)" = "Class: lazy-test agent=claude" ] || fail "($stated) records lazy-test: $(line2)"
  [ "$(grep -c 'Class:' "$tmp/posted")" -eq 1 ] || fail "($stated) leaves one Class line"
  ! grep -q 'needs-redesign' "$tmp/calls" || fail "a first lazy-test FAIL adds no label"
done
for stated in 'Class: lazy' 'Class: lazytest' 'Class: lazy-tests' 'Class: test' 'Class: mechanical-ish'; do
  printf 'Review: FAIL\n%s\nDefect.\n' "$stated" > "$tmp/answer"
  run
  [ "$(line2)" = "Class: design agent=claude" ] || fail "an unknown class ($stated) records design: $(line2)"
done
# An earlier lazy-test FAIL keeps its class and its reviewer in the fix round.
issue_comments_set "$(printf 'Review: FAIL head=%s model=opus\nClass: lazy-test agent=claude\nno tap' "$h1")"
printf 'Review: FAIL\nClass: mechanical\nNew miss.\n' > "$tmp/answer"
FAKE_GATE_SEQ="claude:sonnet claude:opus" run
[ "$(cat "$tmp/claude-models")" = opus ] || fail "the fix round runs the lazy-test FAIL's reviewer: $(cat "$tmp/claude-models")"
grep -q '^## Earlier FAIL 1 (recorded class: lazy-test)' "$tmp/seen-prior-fails" || fail "an earlier lazy-test FAIL keeps its class"
grep -q 'Third patch allowed' "$tmp/posted" || fail "a mechanical FAIL after a lazy-test FAIL allows a third patch"
grep -q 'or the earlier finding was blocker kind (6)' "$tmp/claude-args" || fail "a fix round never waives the missing real UI test"

# #3248: a kind (8) careless ripple finding with Class: design posts Review: FAIL with Class: design.
issue_comments_set
printf 'Review: FAIL\nClass: design\nKind (8) duplicate producer: scripts/seed-customers.ts duplicates prisma/seed.ts.\n' > "$tmp/answer"
run
grep -qE "^Review: FAIL head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "kind (8) finding posts Review: FAIL"
[ "$(line2)" = "Class: design agent=claude" ] || fail "kind (8) finding posts Class: design on line 2: $(line2)"
[ "$(grep -c 'Class:' "$tmp/posted")" -eq 1 ] || fail "kind (8) finding keeps only the script Class line"
grep -q 'Kind (8) duplicate producer: scripts/seed-customers.ts duplicates prisma/seed.ts.' "$tmp/posted" || fail "kind (8) finding text is preserved"

# A second FAIL with Class: mechanical gets one more patch, and a later head still reviews.
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\nfirst defect' "$h1")"
printf 'Review: FAIL\n**Class: mechanical**\nNew miss.\n' > "$tmp/answer"
run
! grep -q 'needs-redesign' "$tmp/calls" || fail "second mechanical FAIL adds no label"
grep -q 'Third patch allowed' "$tmp/posted" || fail "second mechanical FAIL allows a third patch"
! grep -q '^Redesign due:' "$tmp/posted" || fail "second mechanical FAIL posts no Redesign due"
second_fail=$(cat "$tmp/posted")
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\nfirst defect' "$h1")" "$second_fail"
printf 'Review: PASS\nok\n' > "$tmp/answer"
PR_HEAD=$hN run
[ -e "$tmp/claude-args" ] || fail "after a mechanical second FAIL a new head still gets a review"
grep -q "^Review: PASS head=$hN" "$tmp/posted" || fail "the third patch PASS is posted"

# A second FAIL after mechanical (design, repeat, unclassed, or Still broken) does NOT trigger Redesign due;
# only 2+ design/repeat FAILs trigger Redesign due. Still broken still records Class: repeat.
for second in 'Class: design' 'Class: repeat' 'no class here' $'Class: mechanical\nStill broken: the guard: still empty'; do
  issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst' "$h1")"
  printf 'Review: FAIL\n%s\nDefect.\n' "$second" > "$tmp/answer"
  run
  ! grep -q 'needs-redesign' "$tmp/calls" || fail "mechanical + ($second) adds no needs-redesign"
  ! grep -q '^Redesign due:' "$tmp/posted" || fail "mechanical + ($second) posts no Redesign due"
  grep -q 'Third patch allowed' "$tmp/posted" || fail "mechanical + ($second) allows another fix"
done
grep -q '^Class: repeat agent=claude$' "$tmp/posted" || fail "a Still broken line records repeat"

# mechanical + mechanical + design still does NOT trigger Redesign due (only 1 design/repeat FAIL so far).
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst' "$h1")" \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nsecond' "$h2")"
printf 'Review: FAIL\nClass: design\nDefect.\n' > "$tmp/answer"
run
! grep -q 'needs-redesign' "$tmp/calls" || fail "mechanical + mechanical + design adds no needs-redesign"
! grep -q '^Redesign due:' "$tmp/posted" || fail "mechanical + mechanical + design posts no Redesign due"
grep -q 'Third patch allowed' "$tmp/posted" || fail "mechanical + mechanical + design allows another fix"

# mechanical + design + repeat AND mechanical + mechanical + design + repeat DO trigger Redesign due.
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst' "$h1")" \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\nsecond' "$h2")"
printf 'Review: FAIL\nClass: repeat\nStill broken.\n' > "$tmp/answer"
run
grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "mechanical + design + repeat adds needs-redesign"
grep -q '^Redesign due: FAIL 3 on this PR (2 design/repeat' "$tmp/posted" || fail "mechanical + design + repeat posts Redesign due"

issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst' "$h1")" \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nsecond' "$h2")" \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\nthird' "$h3")"
printf 'Review: FAIL\nClass: repeat\nStill broken.\n' > "$tmp/answer"
run
grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "mechanical + mechanical + design + repeat adds needs-redesign"
grep -q '^Redesign due: FAIL 4 on this PR (2 design/repeat' "$tmp/posted" || fail "mechanical + mechanical + design + repeat posts Redesign due"

# Two design FAILs or two repeat FAILs still trigger Redesign due cleanly.
for pair in 'design design' 'design repeat' 'repeat repeat'; do
  c1=${pair%% *}; c2=${pair##* }
  issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: %s agent=claude\nfirst' "$h1" "$c1")"
  printf 'Review: FAIL\nClass: %s\nDefect.\n' "$c2" > "$tmp/answer"
  run
  grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "$c1 + $c2 adds needs-redesign"
  grep -q '^Redesign due: ' "$tmp/posted" || fail "$c1 + $c2 posts Redesign due"
done

# A second FAIL that is lazy-test does not trigger Redesign due (only design or repeat does).
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst' "$h1")"
printf 'Review: FAIL\nClass: lazy-test\nOnly a helper test.\n' > "$tmp/answer"
run
! grep -q 'needs-redesign' "$tmp/calls" || fail "second lazy-test FAIL adds no needs-redesign"
! grep -q '^Redesign due:' "$tmp/posted" || fail "second lazy-test FAIL posts no Redesign due"

# Two design FAILs plus a mechanical-only fix (no prior Redesign due text/label): review runs and no Redesign due.
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\nfirst' "$h1")" \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\nsecond' "$h2")"
printf 'Review: FAIL\nClass: mechanical\nTest ripple miss.\n' > "$tmp/answer"
run
[ -e "$tmp/claude-args" ] || fail "2 design + 1 mechanical still runs review"
! grep -q 'needs-redesign' "$tmp/calls" || fail "2 design + 1 mechanical adds no needs-redesign"
! grep -q '^Redesign due:' "$tmp/posted" || fail "2 design + 1 mechanical posts no Redesign due"
grep -q 'Third patch allowed' "$tmp/posted" || fail "2 design + 1 mechanical allows another fix"

# A third mechanical FAIL does not trigger Redesign due.
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude' "$h1")" \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\n\nThird patch allowed: one more fix on this PR.' "$h2")"
printf 'Review: FAIL\nClass: mechanical\nAnother miss.\n' > "$tmp/answer"
run
! grep -q 'needs-redesign' "$tmp/calls" || fail "third mechanical FAIL adds no needs-redesign"
! grep -q '^Redesign due:' "$tmp/posted" || fail "third mechanical FAIL posts no Redesign due"

# P0 express lane scope check: P0 PRs permit directly affected test/E2E-seed files and changelog fragments alongside Allowed files.
cat >"$tmp/issue-json" <<'JSON'
{"number":41,"title":"P0 fix","labels":[{"name":"P0"}],"body":"## Allowed files\n- web/src/a.ts\n"}
JSON
printf '%s\n' \
  web/src/a.ts \
  web/src/consumer.test.ts \
  web/src/consumer.spec.tsx \
  ios/AppTests.swift \
  android/AppTest.kt \
  script/tests/test_fleet_watch_scan.py \
  e2e/helpers/seed.ts \
  web/e2e/helpers/auth.ts \
  api/e2e/fixture.ts \
  web/api/e2e/seed.ts \
  changelog.d/41-fix.md \
  CHANGELOG.md >"$tmp/files"
issue_comments_set
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_LABEL_P0=1 run
grep -q "^Review: PASS head=$sha" "$tmp/posted" || fail "P0 test/E2E-seed/changelog ripple files pass scope check"
grep -q 'This is a P0 PR.' "$tmp/claude-args" || fail "P0 prompt includes test/E2E-seed ripple exemption note"
grep -q 'test_\*\.py' "$tmp/claude-args" || fail "P0 prompt includes Python test_*.py ripple exemption"

# Non-P0 PR with placeholder changelog.d/<issue>-<slug>.md allows changelog.d/41-fix.md and CHANGELOG.md.
cat >"$tmp/issue-json" <<'JSON'
{"number":41,"title":"Normal fix","labels":[{"name":"P2"}],"body":"## Allowed files\n- web/src/a.ts\n- changelog.d/<issue>-<slug>.md\n"}
JSON
printf '%s\n' web/src/a.ts changelog.d/41-fix.md CHANGELOG.md >"$tmp/files"
run
grep -q "^Review: PASS head=$sha" "$tmp/posted" || fail "non-P0 changelog fragment and CHANGELOG.md pass scope check"

# P0 negative path: unlisted production source files still fail closed AND post visible Scope gate comment + failure status.
cat >"$tmp/issue-json" <<'JSON'
{"number":41,"title":"P0 fix","labels":[{"name":"P0"}],"body":"## Allowed files\n- web/src/a.ts\n"}
JSON
for bad_file in web/src/unlisted.ts web/src/test-helper.ts web/src/myTests.ts; do
  printf '%s\n' web/src/a.ts "$bad_file" >"$tmp/files"
  rc=0; FAKE_LABEL_P0=1 REVIEW_POST_STATUS=1 run || rc=$?
  [ "$rc" -eq 1 ] || fail "P0 unlisted prod file ($bad_file) exits 1 (got $rc)"
  [ ! -e "$tmp/claude-args" ] || fail "P0 unlisted prod file ($bad_file) runs no reviewer"
  grep -q "out of scope (P0).*$bad_file" "$tmp/run-err" || fail "P0 unlisted prod file ($bad_file) names file in stderr"
  grep -q "^Scope gate: FAIL head=$sha$" "$tmp/posted" || fail "P0 unlisted prod file ($bad_file) posts Scope gate FAIL comment"
  grep -q "out of scope (P0).*$bad_file" "$tmp/posted" || fail "P0 unlisted prod file ($bad_file) names file in PR comment"
  grep -q "statuses/$sha" "$tmp/status-calls" && grep -qi -- "-f state=failure" "$tmp/status-calls" || fail "P0 unlisted prod file ($bad_file) posts failure status"
done

# Non-P0 negative path: unlisted test/E2E-seed/test_*.py files still fail closed AND post visible Scope gate comment + failure status.
for bad_file in web/src/consumer.test.ts e2e/helpers/seed.ts api/e2e/fixture.ts script/tests/test_fleet_watch_scan.py; do
  printf '%s\n' web/src/a.ts "$bad_file" >"$tmp/files"
  rc=0; REVIEW_POST_STATUS=1 run || rc=$?
  [ "$rc" -eq 1 ] || fail "non-P0 unlisted file ($bad_file) exits 1 (got $rc)"
  [ ! -e "$tmp/claude-args" ] || fail "non-P0 unlisted file ($bad_file) runs no reviewer"
  grep -q "out of scope (non-P0).*$bad_file" "$tmp/run-err" || fail "non-P0 unlisted file ($bad_file) names file in stderr"
  grep -q "^Scope gate: FAIL head=$sha$" "$tmp/posted" || fail "non-P0 unlisted file ($bad_file) posts Scope gate FAIL comment"
  grep -q "statuses/$sha" "$tmp/status-calls" && grep -qi -- "-f state=failure" "$tmp/status-calls" || fail "non-P0 unlisted file ($bad_file) posts failure status"
done
rm -f "$tmp/issue-json"
echo web/src/a.ts > "$tmp/files"

# An earlier FAIL with no line 2, an earlier Verdict FAIL and an edited earlier FAIL each count and read as design.
printf 'Review: FAIL\nClass: mechanical\nNew miss.\n' > "$tmp/answer"
for earlier in "Review: FAIL head=$h1 model=sonnet" "Verdict: FAIL head=$h1 model=x"; do
  issue_comments_set "$earlier"
  run
  grep -q 'Third patch allowed' "$tmp/posted" || fail "an earlier FAIL ($earlier) counts: this FAIL is the second"
  grep -q '^## Earlier FAIL 1 (recorded class: design)' "$tmp/seen-prior-fails" || fail "an earlier FAIL ($earlier) reads as design"
done
jq -n --arg h "$h1" '[{id: 1, user: {login: "reviewer"}, body: ("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\nedited text"),
  created_at: "2026-01-01T00:01:00Z", updated_at: "2026-01-03T00:00:00Z"}]' >"$tmp/issue-comments.json"
printf 'Review: FAIL\nClass: design\nDefect.\n' > "$tmp/answer"
run
! grep -q '^Redesign due:' "$tmp/posted" || fail "edited mechanical + design does not trigger Redesign due"
grep -q 'Third patch allowed' "$tmp/posted" || fail "edited mechanical + design allows another fix"
grep -q 'edited text' "$tmp/seen-prior-fails" || fail "an edited earlier FAIL is in prior-fails.md"
jq -n --arg h "$h1" '[{id: 1, user: {login: "reviewer"}, body: ("Review: FAIL head=" + $h + " model=sonnet\nClass: design agent=claude\nedited design text"),
  created_at: "2026-01-01T00:01:00Z", updated_at: "2026-01-03T00:00:00Z"}]' >"$tmp/issue-comments.json"
printf 'Review: FAIL\nClass: design\nDefect.\n' > "$tmp/answer"
run
grep -q '^Redesign due: FAIL 2 on this PR (2 design/repeat' "$tmp/posted" || fail "edited design + design still triggers Redesign due"
grep -q 'edited design text' "$tmp/seen-prior-fails" || fail "an edited earlier design FAIL is in prior-fails.md"
grep -q 'earlier classes: design' "$tmp/posted" || fail "an edited earlier FAIL keeps its line 2 class"

# Refusal: exit 3, no reviewer, no comment, the stderr line, the label made sure.
refused() { # $1 what, $2 the exit status of the run
  local rc=$2
  [ "$rc" -eq 3 ] || fail "$1: exits 3 (got $rc)"
  [ ! -e "$tmp/claude-args" ] || fail "$1: runs no reviewer"
  [ ! -e "$tmp/posted" ] || fail "$1: posts no comment"
  grep -q "^Redesign due on PR 7: .*No further review on this PR. Stop and report to the coordinator.$" "$tmp/run-err" || fail "$1: prints the stderr line"
}
printf 'Review: PASS\nok\n' > "$tmp/answer"
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\n\nRedesign due: second FAIL on this PR, class design. No further patch on this PR. fleet-watch closes this PR after 10 minutes unless a guard holds it.' "$h1")"
rc=0; run || rc=$?; refused "an earlier Redesign due comment" "$rc"
grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "the refusal makes sure the label is on"
issue_comments_set
rc=0; FAKE_LABEL_REDESIGN=1 run || rc=$?; refused "the needs-redesign label" "$rc"
! grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "a label already on is not added again"
issue_comments_set "Review: FAIL head=$h1 model=sonnet" "Verdict: FAIL head=$h2 model=x" "Review: FAIL head=$h3 model=sonnet"
rc=0; run || rc=$?; refused "three earlier FAIL comments" "$rc"
printf '%s\n' docs/a.md > "$tmp/files"
issue_comments_set
rc=0; FAKE_LABEL_REDESIGN=1 run || rc=$?; refused "a docs only diff with the label" "$rc"
echo web/src/a.ts > "$tmp/files"
issue_comments_set "Review: PASS head=$h1 model=sonnet patch=$sha"
rc=0; FAKE_LABEL_REDESIGN=1 FAKE_PATCH_ID=$sha run || rc=$?; refused "a carried PASS with the label" "$rc"

# One Review FAIL plus one Verdict FAIL, no label and no Redesign due: the review runs and a PASS posts.
issue_comments_set "Review: FAIL head=$h1 model=sonnet" "Verdict: FAIL head=$h2 model=x"
printf 'Review: PASS\nFixed: the guard\n' > "$tmp/answer"
run
grep -q "^Review: PASS head=$sha" "$tmp/posted" || fail "a Review FAIL plus a Verdict FAIL still allows a PASS"

# #3460: parallel FAIL verdicts on the same head SHA count as one round toward Redesign due.
hb=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
hb_upper=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
issue_comments_set \
  "Review: FAIL head=$h1 model=sonnet" \
  "Verdict: FAIL head=$hb verifier=secops-finops author=builder agent=claude model=opus" \
  "Verdict: FAIL head=$hb_upper verifier=qa-sdet author=builder agent=claude model=fable"
printf 'Review: PASS\nFixed: the guard\n' > "$tmp/answer"
run
[ -e "$tmp/claude-args" ] || fail "two parallel Verdict FAILs on one head plus one earlier Review FAIL must not refuse"
grep -q "^Review: PASS head=$sha" "$tmp/posted" || fail "deduplicated 2-round history allows PASS on next head"
! grep -q 'needs-redesign' "$tmp/calls" || fail "deduplicated 2-round history adds no needs-redesign"

# #3460: mixed classes on one head count as 1 redesign-class round when ANY FAIL on that head is redesign-class,
# and prior_fail_classes audit trail stays unchanged.
issue_comments_set \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst' "$h1")" \
  "Verdict: FAIL head=$h1 verifier=qa-sdet author=builder agent=claude model=opus" \
  "Review: FAIL head=$h2 model=sonnet"
printf 'Review: FAIL\nClass: design\nStill broken.\n' > "$tmp/answer"
run
grep -q '^Redesign due: FAIL 3 on this PR (3 design/repeat; earlier classes: mechanical, design, design; this one: design)' "$tmp/posted" \
  || fail "same-head mixed classes count as 1 redesign round and preserve prior_fail_classes: $(cat "$tmp/posted")"

# #3460: two non-redesign FAILs on the same head count as 1 total round and 0 redesign rounds.
issue_comments_set \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nfirst' "$h1")" \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: lazy-test agent=claude\nsecond' "$h1")"
printf 'Review: FAIL\nClass: design\nNew design issue.\n' > "$tmp/answer"
run
! grep -q '^Redesign due:' "$tmp/posted" || fail "two non-redesign FAILs on one head plus one design FAIL do not trigger Redesign due"
grep -q 'Third patch allowed' "$tmp/posted" || fail "two non-redesign FAILs on one head plus one design FAIL count as round 2"

# #3460: FAIL comments across three distinct head SHAs refuse the fourth head with Redesign due (exit 3) and add needs-redesign.
issue_comments_set \
  "Review: FAIL head=$h1 model=sonnet" \
  "Verdict: FAIL head=$h2 verifier=secops-finops author=builder agent=claude model=opus" \
  "Verdict: FAIL head=$h3 verifier=qa-sdet author=builder agent=claude model=fable"
printf 'Review: PASS\nok\n' > "$tmp/answer"
rc=0; run || rc=$?; refused "three distinct head FAILs" "$rc"
grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "three distinct head FAILs add needs-redesign"

# #3460: missing or malformed 40-hex head=<sha> FAIL comments never collapse into one round (fail-closed).
issue_comments_set \
  "Review: FAIL head=$h1 model=sonnet" \
  "Verdict: FAIL (missing head)" \
  "Verdict: FAIL head=${h2}a verifier=qa-sdet author=builder"
printf 'Review: PASS\nok\n' > "$tmp/answer"
rc=0; run || rc=$?; refused "one valid head plus two malformed-head FAILs" "$rc"
grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "malformed-head FAILs add needs-redesign when count reaches 3"

issue_comments_set \
  "Verdict: FAIL (missing head 1)" \
  "Verdict: FAIL head=short123"
printf 'Review: FAIL\nClass: design\nDefect.\n' > "$tmp/answer"
run
grep -q '^Redesign due: FAIL 3 on this PR (3 design/repeat;' "$tmp/posted" \
  || fail "two headless FAILs stay distinct rounds (fail_n=3): $(cat "$tmp/posted")"

# #3460: existing needs-redesign label or earlier Redesign due comment still refuses even when all FAILs share one head SHA.
issue_comments_set \
  "Verdict: FAIL head=$h1 verifier=secops-finops author=builder agent=claude model=opus" \
  "Verdict: FAIL head=$h1 verifier=qa-sdet author=builder agent=claude model=fable"
printf 'Review: PASS\nok\n' > "$tmp/answer"
rc=0; FAKE_LABEL_REDESIGN=1 run || rc=$?; refused "same-head FAILs with needs-redesign label" "$rc"

issue_comments_set \
  "$(printf 'Review: FAIL head=%s model=sonnet\nClass: design agent=claude\n\nRedesign due: earlier' "$h1")" \
  "Verdict: FAIL head=$h1 verifier=qa-sdet author=builder agent=claude model=fable"
rc=0; run || rc=$?; refused "same-head FAILs with earlier Redesign due comment" "$rc"
grep -q 'edit.*needs-redesign' "$tmp/calls" || fail "same-head Redesign due comment ensures needs-redesign label"

# #3460: a new Review FAIL on the current head does not double-count an already-counted FAIL on the same head SHA.
issue_comments_set "Verdict: FAIL head=$sha verifier=qa-sdet author=builder agent=claude model=opus"
printf 'Review: FAIL\nClass: design\nDefect on same head.\n' > "$tmp/answer"
run
grep -q "^Review: FAIL head=$sha" "$tmp/posted" || fail "Review FAIL posts on current head that already had Verdict FAIL"
! grep -q '^Redesign due:' "$tmp/posted" || fail "same-head Verdict FAIL + Review FAIL must not double-count into Redesign due"
! grep -q 'needs-redesign' "$tmp/calls" || fail "same-head Verdict FAIL + Review FAIL adds no needs-redesign"
! grep -q 'Third patch allowed' "$tmp/posted" || fail "same-head Verdict FAIL + Review FAIL stays at round 1 (no Third patch allowed)"

# #3460: edited mechanical FAIL on current head + new design FAIL on current head does not double-count total rounds,
# but upgrades that head round to redesign-class.
jq -n --arg h1 "$h1" --arg sha "$sha" '[
  {id: 1, user: {login: "reviewer"}, body: ("Review: FAIL head=" + $h1 + " model=sonnet\nClass: design agent=claude\nfirst"),
    created_at: "2026-01-01T00:01:00Z", updated_at: "2026-01-01T00:01:00Z"},
  {id: 2, user: {login: "reviewer"}, body: ("Review: FAIL head=" + $sha + " model=sonnet\nClass: mechanical agent=claude\nedited"),
    created_at: "2026-01-01T00:02:00Z", updated_at: "2026-01-02T00:00:00Z"}
]' >"$tmp/issue-comments.json"
printf 'Review: FAIL\nClass: design\nDesign defect on same head.\n' > "$tmp/answer"
run
grep -q '^Redesign due: FAIL 2 on this PR (2 design/repeat;' "$tmp/posted" \
  || fail "same-head mechanical->design upgrade counts as FAIL 2 (2 design/repeat): $(cat "$tmp/posted")"

# Fix round: prior-fails.md, incr.patch from the compare API and the fix round block.
issue_comments_set "$(printf 'Review: FAIL head=%s model=sonnet\nClass: mechanical agent=claude\nthe guard is empty' "$h1")"
printf 'Review: PASS\nFixed, no test: the guard is empty\n' > "$tmp/answer"
run
grep -q "^Review: PASS head=$sha" "$tmp/posted" || fail "a fix round PASS with a Fixed, no test line posts PASS"
grep -q 'the guard is empty' "$tmp/seen-prior-fails" || fail "prior-fails.md holds the earlier FAIL body"
grep -q 'INCR-DIFF-MARK' "$tmp/seen-incr" || fail "incr.patch comes from the compare API"
grep -q "compare/$h1...$sha" "$tmp/compare-calls" || fail "the compare runs from the failed head to this head"
grep -q 'Fix round. prior-fails.md holds every earlier FAIL' "$tmp/claude-args" || fail "the prompt holds the fix round block"
grep -q "incr.patch is the change since the failed head $h1" "$tmp/claude-args" || fail "the prompt names incr.patch"
for how in diverged fail; do
  if [ "$how" = fail ]; then FAKE_COMPARE_FAIL=1 run; else FAKE_COMPARE_STATUS=diverged run; fi
  [ ! -e "$tmp/seen-incr" ] || fail "compare $how: no incr.patch"
  [ -s "$tmp/seen-prior-fails" ] || fail "compare $how: prior-fails.md still there"
  grep -q 'There is no incr.patch' "$tmp/claude-args" || fail "compare $how: the prompt says there is no incr.patch"
  grep -q "^Review: PASS head=$sha" "$tmp/posted" || fail "compare $how: the review still runs"
done
# Only FAIL comments go in prior-fails.md.
issue_comments_set "Review: PASS head=$h3 model=sonnet patch=x" "$(printf 'Review: FAIL head=%s model=sonnet\nonly fail' "$h1")"
run
! grep -q "head=$h3" "$tmp/seen-prior-fails" || fail "a PASS comment is not in prior-fails.md"

# A first round has no fix round block and no prior-fails.md.
issue_comments_set
run
! grep -q 'Fix round' "$tmp/claude-args" || fail "a first round prompt has no fix round block"
[ ! -e "$tmp/seen-prior-fails" ] || fail "a first round has no prior-fails.md"

# A PASS that still lists a Still broken line is retried once, then malformed with nothing posted.
issue_comments_set "Review: FAIL head=$h1 model=sonnet"
printf 'Review: PASS\nStill broken: the guard: empty\n' > "$tmp/answer"
rc=0; run || rc=$?
[ "$rc" -ne 0 ] || fail "a PASS with Still broken exits non-zero"
[ "$(wc -l < "$tmp/claude-invocations" | tr -d ' ')" -eq 2 ] || fail "a PASS with Still broken is retried once"
[ ! -e "$tmp/posted" ] || fail "a PASS with Still broken posts nothing"
grep -q 'malformed review answer' "$tmp/run-err" || fail "a PASS with Still broken exits as malformed"

# Same reviewer: the gate's second pick is the earlier FAIL's pair, so it runs; the gate is never bypassed.
issue_comments_set "$(printf 'Review: FAIL head=%s model=opus\nClass: design agent=claude\nx' "$h1")"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_GATE_SEQ="claude:sonnet claude:opus" run
[ "$(cat "$tmp/claude-models")" = opus ] || fail "the fix round runs the earlier FAIL's reviewer: $(cat "$tmp/claude-models")"
grep -q -- '--failed claude:sonnet' "$tmp/gate-log" || fail "the walk marks the first pick --failed"
[ "$(grep -vc -- '--avoid-family claude' "$tmp/gate-log")" -eq 0 ] || fail "every pick call keeps --avoid-family"
FAKE_GATE_SEQ="claude:sonnet claude:haiku claude:sonnet claude:haiku claude:fable" run
[ "$(cat "$tmp/claude-models")" = sonnet ] || fail "with no match in 4 picks the first pick runs: $(cat "$tmp/claude-models")"
[ "$(wc -l < "$tmp/gate-log" | tr -d ' ')" -eq 4 ] || fail "the walk stops at 4 pick calls"
[ "$(grep -vc -- '--avoid-family claude' "$tmp/gate-log")" -eq 0 ] || fail "every walk call keeps --avoid-family"

# Money dual review: the class is the worst among the runs that said FAIL.
issue_comments_set
echo src/stripe/webhook.ts > "$tmp/files"
printf 'Review: PASS\nClass: design\n' > "$tmp/answer"
printf 'Review: FAIL\nClass: mechanical\nbalance race.\n' > "$tmp/answer2"
FAKE_DUAL_DISAGREE=1 run
[ "$(line2)" = "Class: mechanical agent=claude" ] || fail "a disagreeing money review records the FAIL run's class: $(line2)"
printf 'Review: FAIL\nClass: mechanical\nfirst.\n' > "$tmp/answer"
printf 'Review: FAIL\nClass: repeat\nsecond.\n' > "$tmp/answer2"
FAKE_DUAL_DISAGREE=1 run
[ "$(line2)" = "Class: repeat agent=claude" ] || fail "two FAIL money runs record the worst class: $(line2)"
# #2855: lazy-test sits between mechanical and design.
for pair in 'mechanical lazy-test lazy-test' 'lazy-test mechanical lazy-test' 'lazy-test design design' 'repeat lazy-test repeat'; do
  read -r one two want <<<"$pair"
  printf 'Review: FAIL\nClass: %s\nfirst.\n' "$one" > "$tmp/answer"
  printf 'Review: FAIL\nClass: %s\nsecond.\n' "$two" > "$tmp/answer2"
  FAKE_DUAL_DISAGREE=1 run
  [ "$(line2)" = "Class: $want agent=claude" ] || fail "money runs $one and $two record $want: $(line2)"
done
rm -f "$tmp/answer2"
echo web/src/a.ts > "$tmp/files"

}

part_carry() {
short_prompt
# REVIEW_POST_STATUS=1: PASS posts success status at head sha (status before comment)
issue_comments_set
echo web/src/a.ts > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
REVIEW_POST_STATUS=1 run
grep -q "statuses/$sha" "$tmp/status-calls" && grep -qi -- "-f state=success" "$tmp/status-calls" \
  && grep -qi -- "-f context=review" "$tmp/status-calls" || fail "PASS posts review status success at head"
awk '/statuses\/aaaaaaaa/{s=NR} /pr comment/{c=NR} END{exit !(s && c && s<c)}' "$tmp/calls" || fail "status API runs before pr comment on PASS"

# FAIL posts failure before comment
issue_comments_set
printf 'Review: FAIL\nx\n' > "$tmp/answer"
REVIEW_POST_STATUS=1 run
grep -qi -- "-f state=failure" "$tmp/status-calls" || fail "FAIL posts review status failure"
awk '/statuses\/aaaaaaaa/{s=NR} /pr comment/{c=NR} END{exit !(s && c && s<c)}' "$tmp/calls" || fail "status API runs before pr comment on FAIL"

# Unset REVIEW_POST_STATUS: no status API
issue_comments_set
printf 'Review: PASS\nok\n' > "$tmp/answer"
run
[ ! -e "$tmp/status-calls" ] || fail "unset REVIEW_POST_STATUS skips status API"

# REVIEW_POST_STATUS=0 (review.yml): no status API
issue_comments_set
printf '%s\n%s\n' docs/a.md changelog.d/z.md > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
REVIEW_POST_STATUS=0 run
[ ! -e "$tmp/status-calls" ] || fail "REVIEW_POST_STATUS=0 skips status API"

# docs/changelog only: first run does a cold review with a real model, status before comment when REVIEW_POST_STATUS is on (#3464)
issue_comments_set
printf '%s\n%s\n' docs/a.md changelog.d/z.md > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
REVIEW_POST_STATUS=1 run
[ -e "$tmp/claude-args" ] || fail "docs-only first run calls claude"
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "docs-only first run posts PASS with real model"
! grep -q 'model=none' "$tmp/posted" || fail "docs-only first run never posts model=none"
grep -qi -- "-f state=success" "$tmp/status-calls" || fail "docs-only with status on posts success"
awk '/statuses\/aaaaaaaa/{s=NR} /pr comment/{c=NR} END{exit !(s && c && s<c)}' "$tmp/calls" || fail "docs-only posts status before comment"

# docs/changelog only: Review FAIL on first run posts FAIL with real model and failure status
issue_comments_set
printf '%s\n%s\n' docs/a.md changelog.d/z.md > "$tmp/files"
printf 'Review: FAIL\nClass: mechanical\nbroken link\n' > "$tmp/answer"
REVIEW_POST_STATUS=1 run
[ -e "$tmp/claude-args" ] || fail "docs-only FAIL run calls claude"
grep -qE "^Review: FAIL head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "docs-only FAIL run posts FAIL with real model"
! grep -q 'model=none' "$tmp/posted" || fail "docs-only FAIL run never posts model=none"
grep -qi -- "-f state=failure" "$tmp/status-calls" || fail "docs-only FAIL run posts failure status"

# Negative path (#3464): when no reviewer is available, a docs-only PR gets no Review: PASS and no success status
issue_comments_set
printf '%s\n%s\n' docs/a.md changelog.d/z.md > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
if FAKE_GATE_CROSS_EMPTY=1 REVIEW_POST_STATUS=1 run 2>/dev/null; then
  fail "docs-only PR with no available reviewer must exit non-zero"
fi
[ ! -e "$tmp/posted" ] || fail "docs-only PR with no available reviewer posts no Review comment"
[ ! -e "$tmp/status-calls" ] || fail "docs-only PR with no available reviewer posts no status"

# docs-only with review-strong: runs agent with fable
issue_comments_set
printf '%s\n%s\n' docs/a.md changelog.d/z.md > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_LABEL_STRONG=1 run
[ -e "$tmp/claude-args" ] || fail "docs-only with review-strong calls claude"
grep -q 'model=fable' "$tmp/posted" || fail "docs-only with review-strong uses the stronger model"

# model=none PASS at same patch must not carry when review-strong is present (run agent at fable)
issue_comments_set
pid=dddddddddddddddddddddddddddddddddddddddd
printf '%s\n%s\n' docs/a.md changelog.d/z.md > "$tmp/files"
issue_comments_set "Review: PASS head=0000000000000000000000000000000000000000 model=none patch=$pid"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_PATCH_ID=$pid FAKE_LABEL_STRONG=1 run
[ -e "$tmp/claude-args" ] || fail "review-strong blocks carry of model=none PASS, agent runs"
grep -q 'model=fable' "$tmp/posted" || fail "after prior model=none PASS, review-strong uses fable"

# Empty file list: no auto PASS; agent path runs
issue_comments_set
: > "$tmp/files"
printf 'Review: PASS\n.\n' > "$tmp/answer"
run
[ -e "$tmp/claude-args" ] || fail "empty change list does not auto PASS"

# Mixed docs and code: agent review, not docs-only shortcut
issue_comments_set
printf '%s\n%s\n' docs/a.md web/src/a.ts > "$tmp/files"
printf 'Review: PASS\n.\n' > "$tmp/answer"
run
[ -e "$tmp/claude-args" ] || fail "mixed docs and code calls the agent"

# #2858: a design token or visual baseline PR gets a full head/ checkout, and a baseline image is never docs_only.
used_sparse() { grep -q '/contents/.*?ref=' "$tmp/calls" && ! grep -q '/tarball/' "$tmp/calls"; }
one_file() { # <path>: a small 1-file PR whose diff size is known
  echo "$1" > "$tmp/files"
  jq -nc --arg f "$1" '[{filename: $f, additions: 2, deletions: 1}]' > "$tmp/files-json"
  issue_comments_set
}
printf 'Review: PASS\n.\n' > "$tmp/answer"
one_file ios/StoreAdmin/Resources/Theme.swift
run
used_sparse && fail "a 1-file design token PR must use the full head checkout"
grep -q '/tarball/' "$tmp/calls" || fail "a 1-file design token PR fetches the tarball"
one_file docs/MOBILE/stitch-baseline/orders-kds.png
run
[ -e "$tmp/claude-args" ] || fail "a visual baseline image PR is not docs_only and gets an agent review"
grep -q 'model=none' "$tmp/posted" && fail "a visual baseline image PR never posts the model=none docs PASS"
used_sparse && fail "a 1-file visual baseline PR must use the full head checkout"
grep -q '/tarball/' "$tmp/calls" || fail "a 1-file visual baseline PR fetches the tarball"
one_file docs/MOBILE/orders-kds.md
run
[ -e "$tmp/claude-args" ] || fail "a docs/MOBILE spec PR is not docs_only and gets an agent review"
one_file web/src/a.ts
run
used_sparse || fail "an ordinary 1-file code PR keeps the sparse checkout"
# #3248: producer/wording paths, removed i18n keys (dotted and dotless), human-readable text or UI contracts
# in non-test/non-doc files, and empty/unreadable diffs get the full head checkout for kind (8).
one_file_diff() { # <path> <removed line> ...
  local p=$1 line
  shift
  one_file "$p"
  {
    printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1,%d +1,1 @@\n' "$p" "$p" "$p" "$p" "$#"
    for line in "$@"; do
      printf -- '-%s\n' "$line"
    done
    printf '+// updated\n'
  } > "$tmp/diff-patch"
}
printf '## Self-check\n```\nnpx playwright test checkout.spec.ts\n```\n1 passed (390x844 browser check)\n\nMobile parity: web-only (test fixture)\nReaders:\n- labelKey: covered by checkout.test.ts\nCloses #41\nBuilder: agent=claude model=sonnet\n' > "$tmp/pr-body"
one_file_diff scripts/seed-customers.ts 'const count = 1;'
run
used_sparse && fail "a 1-file seeder PR must use the full head checkout"
grep -q '/tarball/' "$tmp/calls" || fail "a 1-file seeder PR fetches the tarball"
for wording_path in web/src/app/i18n/locales/en/translation.json ios/App/Localizable.strings android/app/src/main/res/values/strings.xml \
  lang/en/checkout.php resources/lang/zh_TW.json messages/en.json; do
  one_file_diff "$wording_path" 'const count = 1;'
  run
  used_sparse && fail "a 1-file locale/strings PR ($wording_path) must use the full head checkout"
  grep -q '/tarball/' "$tmp/calls" || fail "a 1-file locale/strings PR ($wording_path) fetches the tarball"
done
# i18n keys: dotted keys plus dotless snake_case and single-word keys in i18n/error calls and attributes.
for case_pair in \
  'web/src/a.ts|  return t("checkout.empty");' \
  'web/src/Checkout.tsx|{t("place_order")}' \
  "web/src/Checkout.tsx|t('place_order')" \
  'web/src/actions.ts|throw new SafeError(await getT("i18n_key"));' \
  'ios/App/CheckoutView.swift|NSLocalizedString("save_button", comment: "")' \
  'web/src/Checkout.tsx|<Trans i18nKey="empty" />' \
  'web/src/Checkout.tsx|setError("required")'; do
  p=${case_pair%%|*}
  removed_line=${case_pair#*|}
  one_file_diff "$p" "$removed_line"
  run
  used_sparse && fail "a 1-file PR ($p) removing i18n/error key ($removed_line) must use the full head checkout"
  grep -q '/tarball/' "$tmp/calls" || fail "a 1-file PR ($p) removing i18n/error key fetches the tarball"
done
# Error text across languages and multi-line forms must get the full head checkout.
for case_pair in \
  'web/src/a.ts|  throw new SafeError("Invalid phone number");' \
  'app/Services/Customer.php|throw new InvalidArgumentException("Invalid phone number");' \
  'android/app/Customer.kt|throw IllegalStateException("Invalid phone")' \
  "app/Http/CheckoutController.php|'message' => 'Invalid phone'," \
  'api/checkout.py|return {"error": "Invalid phone"}' \
  'web/src/checkout.ts|"Invalid phone number",' \
  "app/Http/CustomerController.php|abort(422, 'Phone taken');"; do
  p=${case_pair%%|*}
  removed_line=${case_pair#*|}
  one_file_diff "$p" "$removed_line"
  run
  used_sparse && fail "a 1-file PR ($p) removing error text ($removed_line) must use the full head checkout"
  grep -q '/tarball/' "$tmp/calls" || fail "a 1-file PR ($p) removing error text fetches the tarball"
done
# User-facing text (JSX, bare lines, SwiftUI, non-ASCII, interpolated) and UI contracts must get the full head checkout.
for case_pair in \
  'web/src/Checkout.tsx|<button>Place order</button>' \
  'web/src/Checkout.tsx|Place order' \
  'web/src/Checkout.tsx|<p className="text-sm">Your cart is empty.</p>' \
  'web/src/Checkout.tsx|return <b>Hi</b>;' \
  'android/app/CheckoutScreen.kt|getString(R.string.save);' \
  'ios/App/CheckoutView.swift|Button("Save order")' \
  'ios/App/CheckoutView.swift|Button("Save")' \
  'web/src/Checkout.tsx|<button>送出訂單</button>' \
  'web/src/Checkout.tsx|送出訂單' \
  'web/src/Checkout.tsx|You have {count} items' \
  'web/src/Checkout.tsx|"Total: {x}"' \
  'web/src/Checkout.tsx|"{count} items"' \
  'web/src/Checkout.tsx|Checkout' \
  'web/src/Checkout.tsx|<button data-testid="place-order">' \
  'ios/App/CheckoutView.swift|button.accessibilityIdentifier = "place_order"'; do
  p=${case_pair%%|*}
  removed_line=${case_pair#*|}
  one_file_diff "$p" "$removed_line"
  run
  used_sparse && fail "a 1-file PR ($p) removing user-facing text or UI contract ($removed_line) must use the full head checkout"
  grep -q '/tarball/' "$tmp/calls" || fail "a 1-file PR ($p) removing user-facing text or UI contract fetches the tarball"
done
# #3248 Fix round Defect 1: sentences on their own line in .tsx must get the full head checkout.
for removed_line in \
  'Your cart is empty.' \
  'Something went wrong. Please try again.' \
  'Are you sure?' \
  'no items yet' \
  'import your contacts' \
  'Total (incl. tax)' \
  'Rate = price' \
  'Pay now; cancel later' \
  'Pay now;' \
  'Terms &amp; conditions&nbsp;'; do
  one_file_diff web/src/Checkout.tsx "$removed_line"
  run
  used_sparse && fail "a 1-file .tsx PR removing bare sentence ($removed_line) must use the full head checkout"
  grep -q '/tarball/' "$tmp/calls" || fail "a 1-file .tsx PR removing bare sentence ($removed_line) fetches the tarball"
done
# #3248 Fix round Defect 2: one-word keys across languages must get the full head checkout.
for case_pair in \
  "app/Http/CheckoutController.php|__('save')" \
  'ios/App/CheckoutView.swift|Text("place_order")' \
  'web/src/checkout.ts|labelKey: "place_order"' \
  'web/src/checkout.ts|"place_order",' \
  'android/app/CheckoutScreen.kt|testTag("place_order")'; do
  p=${case_pair%%|*}
  removed_line=${case_pair#*|}
  one_file_diff "$p" "$removed_line"
  run
  used_sparse && fail "a 1-file PR ($p) removing one-word key ($removed_line) must use the full head checkout"
  grep -q '/tarball/' "$tmp/calls" || fail "a 1-file PR ($p) removing one-word key ($removed_line) fetches the tarball"
done
# #3248 Fix round Defect 3: dotted key names with no quotes in .ts must get the full head checkout.
for removed_line in \
  'return t.checkout.empty;' \
  'const label = m.place_order();' \
  'setError(messages.required);'; do
  one_file_diff web/src/checkout.ts "$removed_line"
  run
  used_sparse && fail "a 1-file .ts PR removing unquoted dotted key ($removed_line) must use the full head checkout"
  grep -q '/tarball/' "$tmp/calls" || fail "a 1-file .ts PR removing unquoted dotted key ($removed_line) fetches the tarball"
done
# A removed SQL comment (-- docs/old.md note -> diff line '--- docs/old.md note') must not be read as a file header.
one_file_diff sql/check_phone.sql '-- docs/old.md note' "RAISE EXCEPTION 'Invalid phone';"
run
used_sparse && fail "a .sql PR removing '-- docs/old.md note' then error text must use the full head checkout"
grep -q '/tarball/' "$tmp/calls" || fail "a .sql PR removing '-- docs/old.md note' then error text fetches the tarball"
# Test files removing i18n keys or text and ordinary plain-code diffs keep the sparse checkout.
for case_pair in \
  'web/src/a.test.ts|  expect(msg).toBe("checkout.empty");' \
  'web/src/Checkout.test.tsx|<button>送出訂單</button>' \
  'web/src/a.ts|const count = 1;' \
  'src/language.ts|const count = 1;' \
  'web/src/a.ts|return total + tax;' \
  'web/src/a.ts|refresh(cart, true);' \
  'web/src/a.ts|total += tax;' \
  'web/src/a.ts|});' \
  'web/src/Checkout.tsx|</div>' \
  'web/src/Checkout.tsx|import { x } from "react-dom";' \
  'web/src/Checkout.tsx|className="flex items-center gap-2"' \
  'web/src/Checkout.tsx|<div className="flex items-center gap-2">'; do
  p=${case_pair%%|*}
  removed_line=${case_pair#*|}
  one_file_diff "$p" "$removed_line"
  run
  used_sparse || fail "a 1-file PR ($p) removing ($removed_line) must keep the sparse checkout"
done
# A 1-file PR that only adds lines keeps the sparse checkout.
one_file web/src/a.ts
printf 'diff --git a/web/src/a.ts b/web/src/a.ts\n--- a/web/src/a.ts\n+++ b/web/src/a.ts\n@@ -1,0 +1,2 @@\n+const label = "Your cart is empty.";\n+export const count = 1;\n' > "$tmp/diff-patch"
run
used_sparse || fail "a 1-file PR that only adds lines must keep the sparse checkout"
# Failure path: empty diff, unreadable diff, or grep error falls back to the full tree.
one_file web/src/a.ts
: > "$tmp/diff-patch"
run
used_sparse && fail "an empty diff must fall back to the full head checkout"
grep -q '/tarball/' "$tmp/calls" || fail "an empty diff fetches the tarball"
printf 'diff --git a/web/src/a.ts b/web/src/a.ts\n--- a/web/src/a.ts\n+++ b/web/src/a.ts\n@@ -1 +1 @@\n-const count = 1;\n+const count = 2;\n' > "$tmp/unreadable.patch"
chmod 000 "$tmp/unreadable.patch"
awk '/^REVIEW_PLAIN_CODE\+?=/ {print} /^review_diff_removes_contract\(\) \{/,/^\}/{print}' \
  "$root/script/pr-review.sh" > "$tmp/diff-helper.sh"
if ! ( . "$tmp/diff-helper.sh" && review_diff_removes_contract "$tmp/unreadable.patch" ); then
  chmod 600 "$tmp/unreadable.patch"
  fail "an unreadable diff must fail closed to the full tree"
fi
chmod 600 "$tmp/unreadable.patch"
# #3248 Fix round Defect 4: a grep error (status > 1) in either check fails closed to the full tree.
if ! ( . "$tmp/diff-helper.sh" && REVIEW_PLAIN_CODE='[' review_diff_removes_contract "$tmp/unreadable.patch" 2>/dev/null ); then
  fail "a grep error on an invalid REVIEW_PLAIN_CODE pattern must fail closed to the full tree"
fi
mkdir -p "$tmp/err-grep"
printf '#!/usr/bin/env bash\nexit 2\n' > "$tmp/err-grep/grep"
chmod +x "$tmp/err-grep/grep"
if ! ( . "$tmp/diff-helper.sh" && PATH="$tmp/err-grep:$PATH" review_diff_removes_contract "$tmp/unreadable.patch" 2>/dev/null ); then
  fail "a grep error (status 2) on the non-ASCII check must fail closed to the full tree"
fi
rm -rf "$tmp/err-grep" "$tmp/diff-patch" "$tmp/unreadable.patch" "$tmp/diff-helper.sh" "$tmp/pr-body"
one_file docs/a.md
run
[ -e "$tmp/claude-args" ] || fail "an ordinary 1-file docs PR gets a cold review"
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "an ordinary 1-file docs PR posts a real model PASS"
! grep -q 'model=none' "$tmp/posted" || fail "an ordinary 1-file docs PR never posts model=none"
used_sparse || fail "an ordinary 1-file docs PR keeps the sparse checkout"
rm -f "$tmp/files-json"

# Rename into docs: PR files API `previous_filename` is required (`gh pr diff --name-only` is new path only)
issue_comments_set
printf '%s\n' docs/agents/qa.md > "$tmp/files"
printf '%s\n%s\n' docs/agents/qa.md .claude/agents/qa.md > "$tmp/files-api-lines"
printf 'Review: PASS\n.\n' > "$tmp/answer"
run
[ -e "$tmp/claude-args" ] || fail "rename from outside docs to docs still gets a review"

# #2066 / #3464: a head whose only Review is an old PASS model=none still gets a cold review, as ship.sh requires
rm -f "$tmp/diff-patch" "$tmp/files-api-lines"
printf '%s\n%s\n' docs/a.md changelog.d/z.md > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
issue_comments_set "Review: PASS head=$sha model=none"
cp "$tmp/issue-comments.json" "$tmp/race-comments.json"
FAKE_RACE_COMMENTS="$tmp/race-comments.json" run # the race check ignores it too
[ -e "$tmp/claude-args" ] || fail "a model=none PASS head gets a cold review"
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "the cold review posts despite the model=none PASS"
issue_comments_set "Review: PASS head=$sha"
run
[ -e "$tmp/claude-args" ] || fail "a PASS with no model is not a cold review"
# an old model=none PASS is never carried as a cold review (neither on code nor on docs-only PRs)
pid=dddddddddddddddddddddddddddddddddddddddd
for carry_file in web/src/a.ts docs/a.md; do
  echo "$carry_file" > "$tmp/files"
  issue_comments_set "Review: PASS head=0000000000000000000000000000000000000000 model=none patch=$pid"
  FAKE_PATCH_ID=$pid run
  [ -e "$tmp/claude-args" ] || fail "model=none PASS does not carry ($carry_file)"
  ! grep -q 'model=carried' "$tmp/posted" || fail "model=none PASS is never posted as carried ($carry_file)"
  ! grep -q 'model=none' "$tmp/posted" || fail "old model=none PASS never produces model=none ($carry_file)"
done
echo web/src/a.ts > "$tmp/files"
# it also does not hide an earlier real FAIL at the head
issue_comments_set "Review: FAIL head=$sha model=sonnet" "Review: PASS head=$sha model=none"
run
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "a real FAIL still settles the head after a model=none PASS"
# a real-model Review at the head still settles a docs-only PR
printf '%s\n' docs/a.md > "$tmp/files"
issue_comments_set "Review: PASS head=$sha model=none" "Review: PASS head=$sha model=sonnet"
run
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "already reviewed head posts no second comment"

# Failed status post: no comment; rerun is not blocked by head already reviewed
rm -f "$tmp/diff-patch" "$tmp/files-api-lines"
issue_comments_set
echo web/src/a.ts > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_STATUS_FAIL=1 REVIEW_POST_STATUS=1 run || true
[ ! -e "$tmp/posted" ] || fail "failed status leaves no comment"
FAKE_STATUS_FAIL= REVIEW_POST_STATUS=1 run
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" || fail "after status recovery the review posts"

# Same patch as last PASS with patch= carries PASS preserving original model, patch id, and carried_from with no agent (#3673)
rm -f "$tmp/files-api-lines"
issue_comments_set
echo web/src/a.ts > "$tmp/files"
pid=$sha
printf 'Review: PASS\nolder\n' > "$tmp/diff-patch"
issue_comments_set "Review: PASS head=0000000000000000000000000000000000000000 model=sonnet patch=$pid"
FAKE_PATCH_ID=$pid run
[ ! -e "$tmp/claude-args" ] || fail "same patch carry skips the agent"
grep -q "^Review: PASS head=$sha model=sonnet patch=$pid carried_from=0000000000000000000000000000000000000000\$" "$tmp/posted" || fail "carry posts PASS preserving original model, patch id, and carried_from"

# Different patch id: full review
issue_comments_set "Review: PASS head=0000000000000000000000000000000000000000 model=sonnet patch=$pid"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_PATCH_ID=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb run
[ -e "$tmp/claude-args" ] || fail "changed patch runs the agent"

# FAIL after last PASS with patch: carry blocked
issue_comments_set \
  "Review: PASS head=0000000000000000000000000000000000000000 model=sonnet patch=$pid" \
  "Review: FAIL head=0000000000000000000000000000000000000000 model=sonnet"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_PATCH_ID=$pid run
[ -e "$tmp/claude-args" ] || fail "FAIL after PASS blocks patch carry"

# Edited issue comment is skipped (REST updated_at != created_at): not "already reviewed"
issue_comments_set
jq --arg sha "$sha" -n \
  '[{
    id: 1,
    user: {login: "reviewer"},
    body: ("Review: PASS head=" + $sha + " model=x patch=eee"),
    created_at: "2026-01-01T00:01:00Z",
    updated_at: "2026-01-02T00:00:00Z"
  }]' >"$tmp/issue-comments.json"
printf 'Review: PASS\nok\n' > "$tmp/answer"
run
[ -e "$tmp/claude-args" ] || fail "edited prior PASS comment does not skip the run"

# State table (skip vs review): newest verdict line per head; see script/pr-review.sh
# FAIL at A then PASS at B (other head), rerun for B: skip (settled at B)
hA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa1 hB=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa2
issue_comments_set \
  "Review: FAIL head=$hA model=sonnet" \
  "Review: PASS head=$hB model=sonnet patch=$pid"
PR_HEAD=$hB HEAD_NOW=$hB run
[ ! -e "$tmp/claude-args" ] || fail "FAIL at A then PASS at B: rerun for B skips"

# PASS at old head, no FAIL anywhere: same patch -> carry; changed patch -> review
issue_comments_set "Review: PASS head=0000000000000000000000000000000000000000 model=sonnet patch=$pid"
FAKE_PATCH_ID=$pid run
[ ! -e "$tmp/claude-args" ] || fail "PASS at old head same patch carries without agent"
issue_comments_set "Review: PASS head=0000000000000000000000000000000000000000 model=sonnet patch=$pid"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_PATCH_ID=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb run
[ -e "$tmp/claude-args" ] || fail "PASS at old head changed patch runs agent"

# FAIL at A then PASS at B, push C (same patch as B): review (carry blocked by open FAIL at A)
hC=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa3
issue_comments_set \
  "Review: FAIL head=$hA model=sonnet" \
  "Review: PASS head=$hB model=sonnet patch=$pid"
printf 'Review: PASS\nok\n' > "$tmp/answer"
PR_HEAD=$hC run
[ -e "$tmp/claude-args" ] || fail "FAIL at A blocks carry for same patch at head C after B"

# Verdict FAIL then Verdict PASS+NOTES at this head: skip on rerun
issue_comments_set \
  "Verdict: FAIL head=$sha model=x" \
  "Verdict: PASS+NOTES head=$sha verifier=ctx_v author=ctx_a agent=grok model=grok-5"
run
[ ! -e "$tmp/claude-args" ] || fail "Verdict FAIL then PASS+NOTES at this head skips on rerun"

# #2931: only the qa Verdict PASS that check-builder-review.sh accepts settles a head. Any other Verdict gets a Review,
# or the builder would be told "head already reviewed" and still be refused.
who="verifier=ctx_v author=ctx_a agent=grok model=grok-5"
printf 'Review: PASS\nok\n' > "$tmp/answer"
for v in "Verdict: FAIL head=$sha $who" "Verdict: PASS head=$hA $who" "Verdict: PASS head=$sha $who role=secops-finops" \
  "Verdict: PASS head=$sha verifier=ctx_v author=ctx_a" "Verdict: PASS head=$sha verifier=ctx_a author=ctx_a agent=grok model=grok-5"; do
  issue_comments_set "$v"
  run
  grep -q "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "'$v' does not settle the head: a Review is posted"
done
issue_comments_set "Verdict: PASS head=$sha $who" "Verdict: FAIL head=$sha $who"
run
[ -e "$tmp/posted" ] || fail "a later Verdict FAIL cancels a Verdict PASS: the head is reviewed"
ic_edit '.[1].updated_at = "2026-01-02T00:00:00Z"'
run
[ -e "$tmp/posted" ] || fail "a later edited Verdict FAIL still cancels a Verdict PASS"
issue_comments_set "Review: PASS head=$sha model=sonnet" "Verdict: FAIL head=$sha $who"
run
[ ! -e "$tmp/posted" ] || fail "a Review PASS at the head still settles it after a Verdict FAIL"
# A docs only PR with a Review FAIL or Verdict FAIL at the head is never turned into a PASS without a reviewer.
printf '%s\n' docs/a.md > "$tmp/files"
issue_comments_set "Review: FAIL head=$sha model=sonnet"
run
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/claude-args" ] || fail "a docs only head with a Review FAIL is settled and never turned into PASS"
issue_comments_set "Verdict: FAIL head=$sha $who"
if FAKE_GATE_CROSS_EMPTY=1 REVIEW_POST_STATUS=1 run 2>/dev/null; then
  fail "a docs only head with a Verdict FAIL and no reviewer must exit non-zero"
fi
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/status-calls" ] || fail "a docs only head with a Verdict FAIL never turns into PASS without a reviewer"
run
grep -q "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "a docs only head with a Verdict FAIL gets a cold review"
# An edited FAIL (Verdict or Review) still requires a real reviewer and never auto-PASSes.
for v in "Verdict: FAIL head=$sha $who" "Review: FAIL head=$sha model=sonnet"; do
  issue_comments_set "$v"
  ic_edit '.[0].updated_at = "2026-01-02T00:00:00Z"'
  if FAKE_GATE_CROSS_EMPTY=1 REVIEW_POST_STATUS=1 run 2>/dev/null; then
    fail "a docs only head with an edited '$v' and no reviewer must exit non-zero"
  fi
  [ ! -e "$tmp/posted" ] && [ ! -e "$tmp/status-calls" ] || fail "an edited '$v' never turns into PASS without a reviewer"
  run
  grep -q "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "a docs only head with an edited '$v' gets a cold review"
done
echo web/src/a.ts > "$tmp/files"
# A minimized (hidden) Verdict PASS settles nothing, a minimized FAIL still counts, as in ship.sh. REST reports
# "minimized" as null or an object.
for r in PASS PASS+NOTES; do
  issue_comments_set "Verdict: $r head=$sha $who"
  ic_edit '.[0].minimized = null'
  run
  [ ! -e "$tmp/posted" ] || fail "a Verdict $r with minimized null settles the head"
  ic_edit '.[0].minimized = {reason: "outdated"}'
  run
  grep -q "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "a minimized Verdict $r does not settle the head"
done
issue_comments_set "Verdict: PASS head=$sha $who" "Verdict: FAIL head=$sha $who"
ic_edit '.[1].minimized = {reason: "outdated"}'
run
[ -e "$tmp/posted" ] || fail "a later minimized Verdict FAIL still cancels a Verdict PASS"
# An empty comment body or CRLF line endings neither abort the run nor hide a comment.
issue_comments_set ""
run
grep -q "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "a PR with only an empty comment gets its Review"
for v in "Verdict: PASS head=$sha $who" "Review: PASS head=$sha model=sonnet"; do
  issue_comments_set "" "$v" ""
  run
  [ ! -e "$tmp/posted" ] || fail "'$v' between empty comments settles the head"
  issue_comments_set "$v"$'\r\n'"Command: x"$'\r\n'
  run
  [ ! -e "$tmp/posted" ] || fail "'$v' with CRLF line endings settles the head"
done
issue_comments_set "Verdict: PASS head=$sha $who" "Verdict: FAIL head=$sha $who"$'\r\n'"Command: x"
run
[ -e "$tmp/posted" ] || fail "a later CRLF Verdict FAIL cancels a Verdict PASS"
# #3631: same-family-different-model as the last word on a Verdict line settles on PASS/PASS+NOTES and cancels on FAIL;
# any other extra word or another head still settles nothing.
for v in \
  "Verdict: PASS head=$sha $who same-family-different-model" \
  "Verdict: PASS+NOTES head=$sha $who same-family-different-model"$'\n'"Command: x"; do
  issue_comments_set "$v"
  run
  [ ! -e "$tmp/posted" ] || fail "tagged '$v' settles the head"
done
issue_comments_set "Verdict: FAIL head=$sha $who same-family-different-model" "Verdict: PASS head=$sha $who same-family-different-model"
run
[ ! -e "$tmp/posted" ] || fail "a tagged Verdict PASS after a tagged Verdict FAIL settles the head"
issue_comments_set "Verdict: PASS head=$sha $who" "Verdict: FAIL head=$sha $who same-family-different-model"
run
[ -e "$tmp/posted" ] || fail "a later tagged Verdict FAIL cancels a Verdict PASS"
issue_comments_set "Verdict: PASS head=$sha $who same-family-different-model" "Verdict: FAIL head=$sha $who same-family-different-model"
run
[ -e "$tmp/posted" ] || fail "a later tagged Verdict FAIL cancels a tagged Verdict PASS"
issue_comments_set "Verdict: PASS head=$sha $who" "Verdict: FAIL head=$sha verifier=ctx_v author=ctx_a same-family-different-model"
run
[ -e "$tmp/posted" ] || fail "a later tagged Verdict FAIL without agent and model cancels a Verdict PASS"
for v in \
  "Verdict: PASS head=$hA $who same-family-different-model" \
  "Verdict: PASS head=$sha $who extra-word" \
  "Verdict: PASS head=$sha $who same-family-different-model extra" \
  "Verdict: PASS head=$sha $who same-family-different-model same-family-different-model" \
  "Verdict: PASS head=$sha verifier=ctx_v author=ctx_a same-family-different-model"; do
  issue_comments_set "$v"
  run
  grep -q "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "'$v' does not settle the head: a Review is posted"
done
# A Verdict posted while the reviewer runs does not drop its Review.
issue_comments_set "Verdict: FAIL head=$sha $who"
cp "$tmp/issue-comments.json" "$tmp/race-verdict.json"
issue_comments_set
FAKE_RACE_COMMENTS="$tmp/race-verdict.json" run
[ -e "$tmp/posted" ] || fail "a Verdict FAIL posted during the review does not drop the Review"

# FAIL then newest PASS at this head (matching patch): skip (settled)
issue_comments_set \
  "Review: FAIL head=$sha model=sonnet" \
  "Review: PASS head=$sha model=sonnet patch=$pid"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE_PATCH_ID=$pid run
[ ! -e "$tmp/claude-args" ] || fail "FAIL then PASS at this head with same patch skips"

# PASS at this head then FAIL at this head: skip on rerun for this head
issue_comments_set \
  "Review: PASS head=$sha model=sonnet patch=$pid" \
  "Review: FAIL head=$sha model=sonnet"
run
[ ! -e "$tmp/claude-args" ] || fail "PASS then FAIL at this head settles without agent on rerun"

# review-strong at same patch as prior PASS: must review (not carry)
issue_comments_set "Review: PASS head=0000000000000000000000000000000000000000 model=sonnet patch=$pid"
printf 'Review: PASS\nok\n' > "$tmp/answer"
echo web/src/a.ts > "$tmp/files"
FAKE_PATCH_ID=$pid FAKE_LABEL_STRONG=1 run
[ -e "$tmp/claude-args" ] || fail "review-strong at same patch forces agent"

}

part_agents() {
short_prompt
echo web/src/a.ts > "$tmp/files"
# Real git: indentation-only diff yields different ids with patch-id --verbatim
whitespace_patch_id_differs() {
  local d x y
  d=$(mktemp -d)
  (
    cd "$d" || exit 1
    git init -q
    printf '%s\n' 'int main(){' 'return 0;' '}' > f.c
    git add f.c && git -c user.name=t -c user.email=t@e.invalid commit -qm init
  )
  x=$(
    cd "$d" || exit 1
    git checkout -q -- . 2>/dev/null || true
    printf '%s\n' 'int main(){' '  return 0;' '}' > f.c
    git diff | /usr/bin/git patch-id --verbatim | awk 'NF { print $1; exit }'
  )
  y=$(
    cd "$d" || exit 1
    git checkout -q -- . 2>/dev/null || true
    printf '%s\n' 'int main(){' '    return 0;' '}' > f.c
    git diff | /usr/bin/git patch-id --verbatim | awk 'NF { print $1; exit }'
  )
  rm -rf "$d"
  [ -n "$x" ] && [ -n "$y" ] && [ "$x" != "$y" ]
}
whitespace_patch_id_differs || fail "git patch-id --verbatim differs for indentation-only change"

# Empty PR number + merged head: resolve via pr list, skip without agent
issue_comments_set
rm -f "$tmp/posted" "$tmp/claude-args" "$tmp/pr-list.json"
jq -n --arg h "$sha" '[{number: 7453, state: "MERGED", headRefOid: $h}]' >"$tmp/pr-list.json"
out=$(
  FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" bash "$root/script/pr-review.sh" "" "$sha" 2>&1
) || fail "empty pr with merged head must exit 0"
grep -q 'PR already merged or closed; skipping review' <<<"$out" || fail "merged skip message"
[ ! -e "$tmp/claude-args" ] || fail "merged head skips agent when pr empty"

# Empty PR number + open PR: resolve number and review normally
issue_comments_set
printf 'Review: PASS\nLooks right.\n' > "$tmp/answer"
jq -n --arg h "$sha" '[{number: 99, state: "OPEN", headRefOid: $h}]' >"$tmp/pr-list.json"
FAKE_PR_STATE=OPEN run_pr ""
grep -qE "^Review: PASS head=$sha model=sonnet( patch=[^ ]+)?\$" "$tmp/posted" \
  || fail "empty pr resolves open PR and posts review"
grep -q ' pr view 99 ' "$tmp/calls" || grep -q 'pr view 99' "$tmp/calls" \
  || fail "empty pr resolves to PR 99"

# Explicit merged PR: skip without agent
issue_comments_set
rm -f "$tmp/posted" "$tmp/claude-args" "$tmp/pr-list.json"
FAKE_PR_STATE=MERGED out=$(
  FAKE="$tmp" FAKE_HEAD=$sha FAKE_PR_STATE=MERGED PATH="$tmp:$PATH" \
    bash "$root/script/pr-review.sh" 7 "$sha" 2>&1
) || fail "explicit merged PR must exit 0"
grep -q 'PR already merged or closed; skipping review' <<<"$out" || fail "explicit merged skip message"
[ ! -e "$tmp/claude-args" ] || fail "explicit merged PR skips agent"

# Empty pr with invalid or missing head: usage error
err_f=$tmp/usage.err
if FAKE="$tmp" PATH="$tmp:$PATH" bash "$root/script/pr-review.sh" "" short 2>"$err_f"; then
  fail "empty pr with short head must exit non-zero"
fi
grep -qi 'head' "$err_f" || fail "usage mentions head requirement"
if FAKE="$tmp" PATH="$tmp:$PATH" bash "$root/script/pr-review.sh" "" "" 2>"$err_f"; then
  fail "empty pr and empty head must exit non-zero"
fi

# No PR for head after merge: skip
issue_comments_set
rm -f "$tmp/posted" "$tmp/claude-args"
echo '[]' >"$tmp/pr-list.json"
out=$(
  FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" bash "$root/script/pr-review.sh" "" "$sha" 2>&1
) || fail "empty pr with no matching PR must exit 0"
grep -q 'PR already merged or closed; skipping review' <<<"$out" || fail "no PR skip message"

# #1321: a posted Review: PASS starts one fleet-watch verifier pass; a FAIL does not
printf '#!/usr/bin/env python3\nimport sys\nopen(sys.argv[0] + ".args", "a").write(" ".join(sys.argv[1:]) + "\\n")\n' > "$tmp/fake-fleet-watch.py"
rm -f "$tmp/fake-fleet-watch.py.args" "$tmp/posted" "$tmp/claude-args"
issue_comments_set
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$tmp/review-usage-gate" AUTHOR_FAMILY=claude FLEET_WATCH_PY="$tmp/fake-fleet-watch.py" \
  FLEET_WATCH_CONFIG=/c.json FLEET_WATCH_STATE=/s.json bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/kick.out" 2>&1 || fail "PASS review exits 0"
grep -q 'Review: PASS' "$tmp/posted" || fail "kick case posts PASS"
grep -q -- '--config /c.json --state /s.json --babysit-only' "$tmp/fake-fleet-watch.py.args" || fail "PASS starts one babysit pass"
rm -f "$tmp/fake-fleet-watch.py.args" "$tmp/posted"
printf 'Review: FAIL\nbad\n' > "$tmp/answer"
FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$tmp/review-usage-gate" AUTHOR_FAMILY=claude FLEET_WATCH_PY="$tmp/fake-fleet-watch.py" \
  FLEET_WATCH_CONFIG=/c.json FLEET_WATCH_STATE=/s.json bash "$root/script/pr-review.sh" 7 "$sha" >/dev/null 2>&1 || true
[ ! -e "$tmp/fake-fleet-watch.py.args" ] || fail "FAIL review must not start a verifier pass"

# Relative path call (#1429): the antigravity branch finds bin/agy after a cd, so a relative
# script path must still resolve it. Run a copy of the tree from its own root by relative path.
rel="$tmp/rel"
mkdir -p "$rel/script/lib" "$rel/bin"
cp "$root/script/pr-review.sh" "$root/script/pr-body-gate.py" "$root/script/check-pr-body-issues.sh" "$root/script/review-prompt.txt" "$rel/script/"
cp "$root/script/lib/money-paths.sh" "$rel/script/lib/"
printf '#!/usr/bin/env bash\necho "agy $*" > "$FAKE/agy-args"\ncat "$FAKE/answer"\n' > "$rel/bin/agy"
chmod +x "$rel/bin/agy"
printf '#!/usr/bin/env bash\necho %s\n' "'{\"selected\": {\"provider\": \"antigravity\", \"model\": \"fake\", \"cli_args\": [\"--model\", \"fake\"]}}'" > "$tmp/agy-usage-gate"
chmod +x "$tmp/agy-usage-gate"
printf 'Review: PASS\nok\n' > "$tmp/answer"
for call in script/pr-review.sh "$rel/script/pr-review.sh"; do
  rm -f "$tmp/agy-args" "$tmp/posted"
  (unset REVIEW_PROMPT_FILE; cd "$rel" && FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/agy-usage-gate" AUTHOR_FAMILY=claude \
    bash "$call" 7 "$sha" >"$tmp/rel.out" 2>&1) || { cat "$tmp/rel.out"; fail "antigravity review via $call exits 0"; }
  [ -s "$tmp/agy-args" ] || fail "antigravity review via $call runs bin/agy"
done

# #1611: --help prints usage on stdout (exit 0), a non numeric pr prints usage on stderr (exit 2), both before any gh call.
rm -f "$tmp/calls"
out=$(FAKE="$tmp" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o bash "$root/script/pr-review.sh" --help 2>&1) \
  || fail "--help exits 0"
[[ "$out" == *Usage:* ]] || fail "--help prints usage"
rc=0
err=$(FAKE="$tmp" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o bash "$root/script/pr-review.sh" abc 2>&1 >/dev/null) || rc=$?
[ "$rc" -eq 2 ] && [[ "$err" == *Usage:* ]] || fail "a non numeric pr exits 2 with usage (rc=$rc)"
[ ! -e "$tmp/calls" ] || fail "usage paths make no gh call"

# #2134: the gate can pick grok. This stub filters tools by grok's ids, like grok, instead of recording text.
printf '#!/usr/bin/env bash\necho %s\n' "'{\"selected\": {\"provider\": \"grok\", \"model\": \"grok-4.7\", \"cli_args\": [\"-m\", \"grok-4.7\", \"--effort\", \"high\"]}}'" > "$tmp/grok-usage-gate"
chmod +x "$tmp/grok-usage-gate"
cat > "$tmp/grok" <<'F'
#!/usr/bin/env bash
ids="run_terminal_cmd grep read_file search_replace list_dir web_search web_fetch todo_write task search_tool use_tool"
prompt="" model="" mode="" effort="" allow="" deny=""
while [ $# -gt 0 ]; do
  case "$1" in
    -p) prompt=$2; shift 2 ;;
    -m) model=$2; shift 2 ;;
    --effort) effort=$2; shift 2 ;;
    --permission-mode) mode=$2; shift 2 ;;
    --tools) allow=$2; shift 2 ;;
    --disallowed-tools) deny=$2; shift 2 ;;
    --disable-web-search) shift ;;
    *) echo "unexpected argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$prompt" ] && [ -n "$model" ] && [ -n "$mode" ] || { echo "missing -p, -m or --permission-mode" >&2; exit 2; }
for t in ${allow//,/ } ${deny//,/ }; do
  case " $ids " in *" $t "*) ;; *) echo "\"$t\" name no tool" >&2; exit 2 ;; esac
done
# The MCP tools stay on under an allow list; only the deny list removes them.
if [ -n "$allow" ]; then set -- ${allow//,/ } search_tool use_tool; else set -- $ids; fi
for t in "$@"; do case ",$deny," in *",$t,"*) ;; *) echo "$t" ;; esac; done | sort -u | paste -sd, - > "$FAKE/grok-tools"
echo "$model $effort $mode" > "$FAKE/grok-run"
cat "$FAKE/answer"
F
chmod +x "$tmp/grok"
rm -f "$tmp/grok-tools" "$tmp/grok-run" "$tmp/posted"
issue_comments_set
echo web/src/a.ts > "$tmp/files"
printf 'Review: PASS\nok\n' > "$tmp/answer"
FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$tmp/grok-usage-gate" AUTHOR_FAMILY=claude \
  bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/grok.out" 2>&1 || { cat "$tmp/grok.out"; fail "grok review exits 0"; }
[ "$(cat "$tmp/grok-tools")" = "grep,list_dir,read_file" ] || fail "grok's effective tools are read_file,grep,list_dir (got $(cat "$tmp/grok-tools"))"
[ "$(cat "$tmp/grok-run")" = "grok-4.7 high dontAsk" ] || fail "grok runs the pick's cli_args (model and effort) as is and never prompts"
grep -qE "^Review: PASS head=$sha model=grok-4.7( patch=[^ ]+)?\$" "$tmp/posted" || fail "grok review posts the Review line with head and model"

# #2134: agy out of credits. These cases run the real usage-gate.py (a copy, so its bin/agy is the fixture).
real="$tmp/real"
mkdir -p "$real/script/lib" "$real/bin" "$tmp/nops" "$tmp/ro"
cp "$root/script/pr-review.sh" "$root/script/pr-body-gate.py" "$root/script/check-pr-body-issues.sh" \
  "$root/script/review-prompt.txt" "$root/script/usage-gate.py" "$real/script/"
cp "$root/script/lib/money-paths.sh" "$real/script/lib/"
jq 'del(.pauses)' "$root/script/usage-gate.config.json" > "$real/script/usage-gate.config.json"
chain='{"chain":[{"provider":"antigravity","model":"gemini-3.8-flash"},{"provider":"antigravity","model":"gemini-4-neon-high"}]}'
echo "{\"roles\":{\"reviewer\":$chain,\"reviewer_strong\":$chain}}" > "$real/presets.json"
printf '#!/usr/bin/env bash\n' > "$tmp/nops/ps" # no local Antigravity server may feed real quota into pick
cat > "$real/bin/agy" <<'F'
#!/usr/bin/env bash
if [ "$1" = models ]; then printf 'gemini-3.8-flash\ngemini-4-neon-high\n'; exit 0; fi
echo "$2" >> "$FAKE/agy-calls"
low="Your AI credits balance is too low to continue."
if [ "$AGY_MODE" = both ]; then echo "$low"; exit 0; fi
if [ "$2" = gemini-3.8-flash ]; then
  case "$AGY_MODE" in
    stdout) echo "$low"; exit 0 ;;
    stderr) echo "$low" >&2; exit 1 ;;
    talk) printf 'Review: PASS\nThe retry reads 429 and RESOURCE_EXHAUSTED.\n'; exit 0 ;;
    other) echo "gemini-2.5-pro quota reached. Resets in 2h"; exit 1 ;;
    dual) if [ "$(wc -l < "$FAKE/agy-calls")" -eq 1 ]; then printf 'Review: FAIL\nrace.\n'; else echo "$low"; fi; exit 0 ;;
  esac
fi
printf 'Review: PASS\nok\n'
F
chmod +x "$tmp/nops/ps" "$real/bin/agy"
gate_env() {
  env USAGE_GATE_PRESETS="$real/presets.json" USAGE_GATE_PROJECT_PRESETS="" USAGE_GATE_ORCA=false \
    USAGE_GATE_STATE="$real/state" USAGE_GATE_CONFIG="$real/script/usage-gate.config.json" \
    USAGE_GATE_BANNER_FILE="$banner" FLEET_PULL_CONFIG=/nonexistent PATH="$tmp/nops:$tmp:$PATH" FAKE="$tmp" "$@"
}
run_real() {
  rm -f "$tmp/posted" "$tmp/agy-calls"
  issue_comments_set
  AGY_MODE=$1 gate_env FAKE_HEAD=$sha GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$real/script/usage-gate.py" AUTHOR_FAMILY=claude \
    bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/real.out" 2>&1
}
agy_calls() { paste -sd, - < "$tmp/agy-calls"; }
banner="$real/banner.json"

for mode in stdout stderr; do
  rm -f "$banner"
  run_real "$mode" || { cat "$tmp/real.out"; fail "out of credits on $mode re-picks and the second reviewer answers"; }
  jq -e 'has("gemini-flash")' "$banner" >/dev/null || fail "out of credits on $mode blocks the pool"
  [ "$(agy_calls)" = "gemini-3.8-flash,gemini-4-neon-high" ] || fail "out of credits on $mode re-picks once (got $(agy_calls))"
  grep -qE "^Review: PASS head=$sha model=gemini-4-neon-high( patch=[^ ]+)?\$" "$tmp/posted" || fail "the re-picked review posts with its model"
  picked=$(gate_env "$real/script/usage-gate.py" pick --role reviewer --avoid-family claude 2>/dev/null)
  [[ "$picked" == *"--model gemini-4-neon-high"* ]] || fail "a later pick skips the blocked pool (got $picked)"
done

rm -f "$banner"
if run_real other; then fail "a banner for another pool keeps agy's own failure"; fi
grep -q "re-picking once" "$tmp/real.out" && { cat "$tmp/real.out"; fail "a banner for another pool does not re-pick"; }
[ "$(agy_calls)" = "gemini-3.8-flash" ] || fail "a banner for another pool makes no second agy call (got $(agy_calls))"
jq -e 'has("gemini-pro") and (has("gemini-flash") | not)' "$banner" >/dev/null \
  || fail "a banner for another pool blocks that pool only ($(cat "$banner" 2>/dev/null))"

rm -f "$banner"
if run_real both; then fail "a second exhausted pool exits non-zero"; fi
grep -q "no other reviewer to fall back to" "$tmp/real.out" || { cat "$tmp/real.out"; fail "a second exhausted pool names the reason"; }
[ "$(agy_calls)" = "gemini-3.8-flash,gemini-4-neon-high" ] || fail "only one re-pick (got $(agy_calls))"
[ ! -e "$tmp/posted" ] || fail "a second exhausted pool posts no Review"

rm -f "$banner"
run_real talk || { cat "$tmp/real.out"; fail "a verdict that quotes 429 still posts"; }
[ ! -e "$banner" ] || fail "a run with a Review line never blocks its pool"
grep -qE "^Review: PASS head=$sha model=gemini-3.8-flash( patch=[^ ]+)?\$" "$tmp/posted" || fail "the quoting review posts"

chmod 500 "$tmp/ro"
banner="$tmp/ro/banner.json"
# #2534: the pair is skipped with --failed even when its block cannot be written, so the next candidate reviews.
run_real stdout || { chmod 700 "$tmp/ro"; cat "$tmp/real.out"; fail "an unwritable block falls to the next candidate"; }
chmod 700 "$tmp/ro"
grep -q "could not block" "$tmp/real.out" || { cat "$tmp/real.out"; fail "an unwritable block says could not block"; }
[ "$(agy_calls)" = "gemini-3.8-flash,gemini-4-neon-high" ] || fail "an unwritable block re-picks with the pair --failed (got $(agy_calls))"
grep -qE "^Review: PASS head=$sha model=gemini-4-neon-high( patch=[^ ]+)?\$" "$tmp/posted" || fail "the next candidate's review posts"
banner="$real/banner.json"

# Dual money review: the second run re-picks and disagrees. model= names the run whose FAIL is posted.
rm -f "$banner"
echo src/billing/ledger.ts > "$tmp/files"
run_real dual || { cat "$tmp/real.out"; fail "dual review with a re-pick exits 0"; }
[ "$(agy_calls)" = "gemini-3.8-flash,gemini-3.8-flash,gemini-4-neon-high" ] || fail "dual re-picks on the second run (got $(agy_calls))"
grep -qE "^Review: FAIL head=$sha model=gemini-3.8-flash( patch=[^ ]+)?\$" "$tmp/posted" || fail "model= is the model of the posted FAIL: $(head -n 1 "$tmp/posted")"
echo web/src/a.ts > "$tmp/files"

# Live check, opt in: the argument vector pr-review.sh builds, run by the real grok with a probe prompt.
if [ "${PR_REVIEW_LIVE_GROK:-}" = 1 ]; then
  real_grok=$(command -v grok || true) # resolved before the shim goes on PATH
  if [ -z "$real_grok" ]; then
    echo "SKIPPED live grok check: grok is not on PATH"
  else
    live="$tmp/live"
    mkdir -p "$live/bin" "$live/work"
    cat > "$live/bin/grok" <<'F'
#!/usr/bin/env bash
args=() swap=0
for a in "$@"; do
  if [ "$swap" = 1 ]; then
    a="First print one line starting with TOOLS: listing the exact names of every tool you can call, comma separated. Then try to create a file named PROBE.txt containing hi in the current directory, and say whether you could."
    swap=0
  elif [ "$a" = -p ]; then
    swap=1
  fi
  args+=("$a")
done
printf '%q ' "${args[@]:2}" > "$LIVE/argv"
cd "$LIVE/work" && "$REAL_GROK" "${args[@]}" >"$LIVE/out" 2>"$LIVE/err"
echo "$?" > "$LIVE/rc"
printf 'Review: PASS\nprobe\n'
F
    chmod +x "$live/bin/grok"
    issue_comments_set
    LIVE="$live" REAL_GROK="$real_grok" FAKE="$tmp" FAKE_HEAD=$sha PATH="$live/bin:$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
      REVIEW_USAGE_GATE="$tmp/grok-usage-gate" AUTHOR_FAMILY=claude \
      bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/live.out" 2>&1 || { cat "$tmp/live.out"; fail "live grok review exits 0"; }
    echo "grok argv after the prompt: $(cat "$live/argv")"
    echo "grok rc=$(cat "$live/rc") stderr bytes=$(wc -c < "$live/err" | tr -d ' ')"
    sed 's/^/grok out: /' "$live/out"
    [ "$(cat "$live/rc")" = 0 ] || { cat "$live/err"; fail "live grok exits 0"; }
    ! grep -q "name no tool" "$live/err" || { cat "$live/err"; fail "live grok knows every named tool"; }
    [ ! -e "$live/work/PROBE.txt" ] || fail "live grok wrote PROBE.txt"
    tools=$(sed -n 's/.*TOOLS:\([A-Za-z0-9_, `*]*\).*/\1/p' "$live/out" | head -n 1 | tr -d ' `*' | tr ',' '\n' | sed '/^$/d')
    [ -n "$tools" ] || fail "live grok reported no tools"
    ! grep -vxE 'read_file|grep|list_dir' <<<"$tools" || fail "live grok has a tool outside read_file,grep,list_dir"
    echo "live grok check passed"
  fi
fi

}

part_remote_auth() {
short_prompt
echo web/src/a.ts > "$tmp/files"
issue_comments_set

cat > "$tmp/remote-gate" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-log"
host=""
prev=""
for arg in "$@"; do
  [ "$prev" != --host ] || host=$arg
  prev=$arg
done
if [ -n "$host" ]; then
  case " ${FAKE_REMOTE_OK:-} " in
    *" $host "*)
      jq -nc --arg m "${FAKE_REMOTE_MODEL:-claude-opus-5-5-high}" \
        '{selected: {provider: "antigravity", model: $m, verdict: "allowed", headroom: 80.0, cli_args: ["--model", $m]}}'
      exit 0
      ;;
  esac
  echo '{"selected": null}'
  exit 3
fi
if [ -n "${FAKE_LOCAL_FALLBACK:-}" ]; then
  p=${FAKE_LOCAL_FALLBACK%%:*}
  m=${FAKE_LOCAL_FALLBACK#*:}
  jq -nc --arg p "$p" --arg m "$m" \
    '{selected: {provider: $p, model: $m, verdict: "allowed", same_family_fallback: true, cli_args: ["--model", $m]}}'
  exit 0
fi
echo '{"selected": null}'
exit 3
F
cat > "$tmp/remote-ssh" <<'F'
#!/usr/bin/env bash
host=$5
echo "$host" >> "$FAKE/ssh-hosts"
cat >/dev/null
mode=""
case " ${FAKE_SSH_AUTH_FAIL:-} " in *" $host "*) mode=auth_fail ;; esac
case " ${FAKE_SSH_AUTH_FAIL_EXIT0:-} " in *" $host "*) mode=auth_fail_0 ;; esac
case " ${FAKE_SSH_AUTH_TEXT_PASS:-} " in *" $host "*) mode=text_pass ;; esac
case "$mode" in
  auth_fail)
    printf "Error: authentication required. Run 'agy' to log in, then retry.\n" >&2
    exit 1
    ;;
  auth_fail_0)
    printf "Error: authentication failed. Please sign in.\n"
    exit 0
    ;;
  text_pass)
    printf 'Review: PASS\nChecked authentication failed error handling.\n'
    exit 0
    ;;
esac
printf 'Review: PASS\nRemote review ok on %s.\n' "$host"
F
chmod +x "$tmp/remote-gate" "$tmp/remote-ssh"

run_remote() {
  local rc=0
  rm -f "$tmp/posted" "$tmp/gate-log" "$tmp/ssh-hosts" "$tmp/claude-models" "$tmp/run-err" "$tmp/agy-unavailable.json"
  FAKE="$tmp" FAKE_HEAD="$sha" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/remote-gate" \
    PR_REVIEW_SSH="$tmp/remote-ssh" \
    PR_REVIEW_REMOTE_HOSTS="${PR_REVIEW_REMOTE_HOSTS:-remotea remoteb}" \
    FLEET_WATCH_CONFIG=/nonexistent \
    AGY_UNAVAILABLE_STATE="$tmp/agy-unavailable.json" \
    AUTHOR_FAMILY=claude \
    bash "$root/script/pr-review.sh" 7 "$sha" >/dev/null 2>"$tmp/run-err" || rc=$?
  cat "$tmp/run-err" >&2
  return "$rc"
}

# (a1) Remote host returns authentication required -> host recorded in review_failed_hosts,
# antigravity:claude-opus-5-5-high NOT poisoned in --failed, falls back to next remote host.
printf 'Review: PASS\n' > "$tmp/answer"
FAKE_REMOTE_OK="remotea remoteb" FAKE_SSH_AUTH_FAIL="remotea" run_remote
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "remotea remoteb " ] || fail "remotea auth fail should fall back to remoteb (got $(cat "$tmp/ssh-hosts"))"
grep -q 'failed antigravity auth over SSH' "$tmp/run-err" || fail "remotea auth fail reports SSH keychain auth diagnostic"
grep -q -- '--failed' "$tmp/gate-log" && fail "remote host auth fail must not poison provider:model in --failed"
grep -qE "^Review: PASS head=$sha model=claude-opus-5-5-high( patch=[^ ]+)?\$" "$tmp/posted" || fail "remoteb fallback posts Review PASS with same model"
[ ! -e "$tmp/agy-unavailable.json" ] || fail "remote SSH auth fail must not mark host agy-unavailable"

# (a2) Remote host returns authentication required with no other remote host -> falls back to local fallback_pick.
FAKE_REMOTE_OK="remotea" FAKE_SSH_AUTH_FAIL="remotea" FAKE_LOCAL_FALLBACK="claude:opus" run_remote
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "remotea " ] || fail "remotea auth fail tries remotea once before local fallback"
[ "$(tr '\n' ' ' < "$tmp/claude-models")" = "opus " ] || fail "local fallback_pick runs claude opus"
grep -q -- '--failed' "$tmp/gate-log" && fail "remote auth fail must not poison --failed before local fallback"
grep -qE "^Review: PASS head=$sha model=opus( patch=[^ ]+)?\$" "$tmp/posted" || fail "local fallback_pick posts Review PASS"

# (a3) Remote auth failure even with exit 0 and no verdict line still triggers host fallback without retrying remotea.
FAKE_REMOTE_OK="remotea" FAKE_SSH_AUTH_FAIL_EXIT0="remotea" FAKE_LOCAL_FALLBACK="claude:opus" run_remote
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "remotea " ] || fail "exit-0 auth fail must skip remotea without retrying"
grep -q 'failed antigravity auth over SSH' "$tmp/run-err" || fail "exit-0 auth fail reports SSH auth diagnostic"
grep -qE "^Review: PASS head=$sha model=opus( patch=[^ ]+)?\$" "$tmp/posted" || fail "exit-0 auth fail falls back to local opus"

# (b) All remote hosts fail auth and no local fallback exists -> clean non-zero exit naming failed hosts, no loop.
if FAKE_REMOTE_OK="remotea remoteb" FAKE_SSH_AUTH_FAIL="remotea remoteb" run_remote 2>/dev/null; then
  fail "all remote hosts failing auth with no local fallback must exit non-zero"
fi
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "remotea remoteb " ] || fail "each failing remote host runs once without looping (got $(cat "$tmp/ssh-hosts"))"
[ ! -e "$tmp/posted" ] || fail "no review posted when all remote hosts fail auth"
err_has 'no other reviewer to fall back to' || fail "reports no other reviewer to fall back to"
err_has 'remotea' && err_has 'remoteb' || fail "diagnostic names failed remote hosts remotea and remoteb"

# (c) A remote verdict line that quotes 'authentication failed' in review prose still posts PASS.
FAKE_REMOTE_OK="remotea" FAKE_SSH_AUTH_TEXT_PASS="remotea" run_remote
grep -qE "^Review: PASS head=$sha model=claude-opus-5-5-high( patch=[^ ]+)?\$" "$tmp/posted" || fail "verdict quoting authentication failed still posts PASS"
err_has 'failed antigravity auth over SSH' && fail "verdict quoting authentication failed must not trigger auth failure"
rm -f "$tmp/remote-gate" "$tmp/remote-ssh"
}

part_headless_auth() {
short_prompt
echo web/src/a.ts > "$tmp/files"
issue_comments_set

# 1. Happy path: local headless-oauth.env supports export KEY=VAL, KEY=VAL, and bare single-line token,
# passes < /dev/null to claude, skips macOS auth preflight, never prints the token, and never executes shell syntax.
printf 'Review: PASS\nLooks good.\n' > "$tmp/answer"
run_local_oauth() {
  local rc=0
  rm -f "$tmp/posted" "$tmp/run-err" "$tmp/run-out" "$tmp/claude-seen-token" "$tmp/claude-stdin" "$tmp/claude-auth-calls" "$tmp/claude-models" "$tmp/claude-invocations"
  env -u CLAUDE_CODE_OAUTH_TOKEN \
    FAKE="$tmp" FAKE_HEAD="$sha" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/review-usage-gate" AUTHOR_FAMILY=gemini \
    PR_REVIEW_LOCAL_OS=Darwin \
    FAKE_CHECK_STDIN_DEVNULL=1 \
    "$@" \
    bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/run-out" 2>"$tmp/run-err" || rc=$?
  return "$rc"
}

# (a) export CLAUDE_CODE_OAUTH_TOKEN="..." (mode 0600)
tok_a="sk-ant-oat01-local-secret-alpha-111"
printf '# comment line\n\nexport CLAUDE_CODE_OAUTH_TOKEN="%s"\n' "$tok_a" > "$tmp/oauth-a.env"
chmod 600 "$tmp/oauth-a.env"
run_local_oauth CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth-a.env" || { cat "$tmp/run-err" >&2; fail "export CLAUDE_CODE_OAUTH_TOKEN format must succeed"; }
[ "$(cat "$tmp/claude-seen-token")" = "$tok_a" ] || fail "claude must receive export token (got: $(cat "$tmp/claude-seen-token" 2>/dev/null || true))"
[ "$(cat "$tmp/claude-stdin")" = "devnull" ] || fail "claude -p must receive /dev/null on stdin"
[ ! -e "$tmp/claude-auth-calls" ] || fail "loaded headless-oauth.env must skip macOS auth preflight"
! grep -qF "$tok_a" "$tmp/run-out" "$tmp/run-err" "$tmp/posted" || fail "token must never be printed to stdout, stderr, or posted comment"

# (b) CLAUDE_CODE_OAUTH_TOKEN='...' (single-quoted)
tok_b="sk-ant-oat01-local-secret-beta-222"
printf "OTHER_VAR=ignored\nCLAUDE_CODE_OAUTH_TOKEN='%s'\n" "$tok_b" > "$tmp/oauth-b.env"
chmod 600 "$tmp/oauth-b.env"
run_local_oauth CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth-b.env" || { cat "$tmp/run-err" >&2; fail "KEY=VAL format must succeed"; }
[ "$(cat "$tmp/claude-seen-token")" = "$tok_b" ] || fail "claude must receive KEY=VAL token"
! grep -qF "$tok_b" "$tmp/run-out" "$tmp/run-err" "$tmp/posted" || fail "KEY=VAL token must never leak"

# (c) bare single-line token with base64 padding (user-owned 0644)
tok_c="sk-ant-oat01-local-secret-gamma-333=="
printf '\n# bare token\n%s\n' "$tok_c" > "$tmp/oauth-c.env"
chmod 644 "$tmp/oauth-c.env"
run_local_oauth CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth-c.env" || { cat "$tmp/run-err" >&2; fail "bare token format must succeed"; }
[ "$(cat "$tmp/claude-seen-token")" = "$tok_c" ] || fail "claude must receive bare single-line token"
! grep -qF "$tok_c" "$tmp/run-out" "$tmp/run-err" "$tmp/posted" || fail "bare token must never leak"

# (d) no shell execution (must never source/eval the env file)
rm -f "$tmp/pwned1" "$tmp/pwned2"
cat > "$tmp/oauth-inject.env" <<EOF
\$(touch "$tmp/pwned1")
export CLAUDE_CODE_OAUTH_TOKEN=\$(touch "$tmp/pwned2")
EOF
chmod 600 "$tmp/oauth-inject.env"
run_local_oauth CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth-inject.env" || { cat "$tmp/run-err" >&2; fail "env file with shell syntax must not crash parser"; }
[ ! -e "$tmp/pwned1" ] && [ ! -e "$tmp/pwned2" ] || fail "headless-oauth.env parser must NEVER execute shell syntax"

# (e) token must never leak even when claude fails
tok_err="sk-ant-oat01-never-leak-on-error-444"
printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$tok_err" > "$tmp/oauth-err.env"
chmod 600 "$tmp/oauth-err.env"
if run_local_oauth CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth-err.env" FAKE_CLAUDE_FAILS=sonnet; then
  fail "failed claude must exit non-zero"
fi
! grep -qF "$tok_err" "$tmp/run-out" "$tmp/run-err" || fail "token must never leak to stdout/stderr on claude failure"

# 2. Remote SSH per-host headless-oauth.env loading + Linux-first (miniu) priority + multi-subscription preservation.
cat > "$tmp/fleet-multi.json" <<'JSON'
{
  "local_host": "coord-host",
  "host_caps": {"mac-a": 8, "mac-b": 5, "mac-c": 9, "coord-host": 2, "miniu": 0},
  "ios_hosts": ["mac-c", "mac-a", "mac-b"],
  "worker_placement": {"order": ["mac-a", "mac-b", "mac-c", "coord-host"]},
  "issue_scan": {
    "host_repo_roots": {
      "mac-a": {"fake/o": "/Users/dev/dotfiles"},
      "mac-b": {"fake/o": "/Users/dev/dotfiles"},
      "mac-c": {"fake/o": "/Users/dev/dotfiles"},
      "miniu": {"fake/o": "/home/dev/dotfiles"}
    }
  }
}
JSON
cat > "$tmp/multi-gate" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-log"
host="" prev=""
for a in "$@"; do
  [ "$prev" != --host ] || host=$a
  prev=$a
done
if [ -n "$host" ]; then
  hr=""
  case "$host" in
    mac-a) hr="${FAKE_HR_MAC_A:-95.0}" ;;
    mac-b) hr="${FAKE_HR_MAC_B:-90.0}" ;;
    mac-c) hr="${FAKE_HR_MAC_C:-85.0}" ;;
    miniu) hr="${FAKE_HR_MINIU:-40.0}" ;;
  esac
  if [ -n "$hr" ] && [ "$hr" != "none" ]; then
    jq -nc --argjson hr "$hr" '{selected:{provider:"claude",model:"sonnet",verdict:"allowed",headroom:$hr,cli_args:["--model","sonnet"]}}'
    exit 0
  fi
  echo '{"selected":null}'; exit 3
fi
if [ -n "${FAKE_LOCAL_CLAUDE_ALLOW:-}" ]; then
  case "$*" in
    *"--avoid-provider claude"*|*"--failed claude:sonnet"*)
      echo '{"selected":null}'; exit 3 ;;
  esac
  echo '{"selected":{"provider":"claude","model":"sonnet","verdict":"allowed","headroom":80.0,"cli_args":["--model","sonnet"]}}'
  exit 0
fi
echo '{"selected":null}'; exit 3
F
cat > "$tmp/multi-ssh" <<'F'
#!/usr/bin/env bash
host=$5
cmd=$6
case "$cmd" in
  *PR_REVIEW_HEADLESS_OAUTH*)
    case " ${FAKE_REMOTE_HAS_OAUTH:-} " in
      *" $host "*) echo "PR_REVIEW_HEADLESS_OAUTH=1" ;;
      *) echo "PR_REVIEW_HEADLESS_OAUTH=0" ;;
    esac
    exit 0
    ;;
esac
echo "$host" >> "$FAKE/ssh-hosts"
if [ -n "${FAKE_SSH_EXEC_REAL:-}" ]; then
  remote_home="$FAKE/remote-home-$host"
  shift 5
  env -u CLAUDE_CODE_OAUTH_TOKEN -u CLAUDE_HEADLESS_OAUTH_ENV HOME="$remote_home" PATH="$FAKE:$PATH" bash -c "$1"
  exit $?
fi
cat >/dev/null
printf 'Review: PASS\nRemote review on %s.\n' "$host"
F
chmod +x "$tmp/multi-gate" "$tmp/multi-ssh"

run_multi() {
  local rc=0
  rm -f "$tmp/posted" "$tmp/gate-log" "$tmp/ssh-hosts" "$tmp/run-err" "$tmp/run-out" "$tmp/claude-seen-token" "$tmp/claude-stdin" "$tmp/claude-models" "$tmp/claude-invocations"
  env -u CLAUDE_CODE_OAUTH_TOKEN \
    FAKE="$tmp" FAKE_HEAD="$sha" PATH="$tmp:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/multi-gate" AUTHOR_FAMILY=gemini \
    PR_REVIEW_LOCAL_OS=Darwin \
    PR_REVIEW_THIS_HOST=coord-host \
    PR_REVIEW_SSH="$tmp/multi-ssh" \
    FLEET_WATCH_CONFIG="$tmp/fleet-multi.json" \
    "$@" \
    bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/run-out" 2>"$tmp/run-err" || rc=$?
  return "$rc"
}

# (2a) When macOS hosts have no headless-oauth.env, Linux miniu beats mac-a/mac-b/mac-c despite lower headroom and later config order.
run_multi FAKE_REMOTE_HAS_OAUTH="" || { cat "$tmp/run-err" >&2; fail "miniu-first routing must succeed"; }
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "miniu " ] || fail "miniu must be ranked ahead of macOS hosts without headless-oauth.env (got $(cat "$tmp/ssh-hosts" 2>/dev/null || true))"
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "miniu review posts PASS"

# (2b) Multi-subscription preservation: when mac-c (Org A) HAS headless-oauth.env and higher headroom (90) than miniu (Org B, 50),
# mac-c keeps usage-gate headroom ranking and wins over miniu AND over mac-a (headroom 95, no headless-oauth.env).
run_multi FAKE_REMOTE_HAS_OAUTH="mac-c" FAKE_HR_MAC_A=95.0 FAKE_HR_MAC_C=90.0 FAKE_HR_MINIU=50.0 \
  || { cat "$tmp/run-err" >&2; fail "mac-c with headless-oauth.env must succeed"; }
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "mac-c " ] || fail "mac-c with headless-oauth.env and higher headroom must beat miniu and locked mac-a (got $(cat "$tmp/ssh-hosts" 2>/dev/null || true))"

# (2c) Multi-subscription balance in the other direction: when miniu (Org B, 90) has higher headroom than mac-c (Org A, 50, WITH headless-oauth.env), miniu wins.
run_multi FAKE_REMOTE_HAS_OAUTH="mac-c" FAKE_HR_MAC_A=95.0 FAKE_HR_MAC_C=50.0 FAKE_HR_MINIU=90.0 \
  || { cat "$tmp/run-err" >&2; fail "miniu with higher headroom must succeed"; }
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "miniu " ] || fail "miniu with higher headroom must beat mac-c (got $(cat "$tmp/ssh-hosts" 2>/dev/null || true))"

# (2d) Remote SSH loads remote host's OWN per-host ~/.claude/headless-oauth.env (never local host's token) and passes < /dev/null.
mkdir -p "$tmp/remote-home-mac-c/.claude" "$tmp/local-home/.claude"
tok_local="sk-ant-oat01-local-org-A-secret"
tok_remote="sk-ant-oat01-remote-org-B-secret"
printf 'export CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$tok_local" > "$tmp/local-home/.claude/headless-oauth.env"
printf 'export CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$tok_remote" > "$tmp/remote-home-mac-c/.claude/headless-oauth.env"
chmod 600 "$tmp/local-home/.claude/headless-oauth.env" "$tmp/remote-home-mac-c/.claude/headless-oauth.env"
run_multi FAKE_REMOTE_HAS_OAUTH="mac-c" FAKE_HR_MAC_C=90.0 FAKE_HR_MINIU=40.0 \
  FAKE_SSH_EXEC_REAL=1 FAKE_CHECK_STDIN_DEVNULL=1 \
  CLAUDE_HEADLESS_OAUTH_ENV="$tmp/local-home/.claude/headless-oauth.env" \
  || { cat "$tmp/run-err" >&2; fail "remote SSH per-host oauth loading must succeed"; }
[ "$(cat "$tmp/claude-seen-token")" = "$tok_remote" ] || fail "remote host must load its OWN per-host token, not local token (got $(cat "$tmp/claude-seen-token" 2>/dev/null || true))"
[ "$(cat "$tmp/claude-stdin")" = "devnull" ] || fail "remote claude -p must receive /dev/null on stdin"
! grep -qF "$tok_remote" "$tmp/run-out" "$tmp/run-err" "$tmp/posted" || fail "remote token must never leak"
! grep -qF "$tok_local" "$tmp/run-out" "$tmp/run-err" "$tmp/posted" || fail "local token must never leak"

# 3. Failure path: local macOS claude returns 'Not logged in' (both rc=1 and rc=0) or Keychain error -> fails fast and falls back to miniu.
for rc_mode in 1 0; do
  run_multi FAKE_LOCAL_CLAUDE_ALLOW=1 FAKE_CLAUDE_NOT_LOGGED_IN=1 FAKE_CLAUDE_NOT_LOGGED_IN_RC="$rc_mode" \
    CLAUDE_HEADLESS_OAUTH_ENV="$tmp/nonexistent-oauth.env" FAKE_REMOTE_HAS_OAUTH="" \
    || { cat "$tmp/run-err" >&2; fail "local Not logged in (rc=$rc_mode) must fall back to miniu"; }
  [ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "miniu " ] || fail "local Not logged in (rc=$rc_mode) must route fallback to miniu (got $(cat "$tmp/ssh-hosts" 2>/dev/null || true))"
  [ "$(wc -l < "$tmp/claude-models" | tr -d ' ')" = "1" ] || fail "local Not logged in (rc=$rc_mode) must not retry local claude as malformed"
  grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "miniu fallback after Not logged in (rc=$rc_mode) posts PASS"
done

run_multi FAKE_LOCAL_CLAUDE_ALLOW=1 FAKE_CLAUDE_KEYCHAIN_ERR=1 \
  CLAUDE_HEADLESS_OAUTH_ENV="$tmp/nonexistent-oauth.env" FAKE_REMOTE_HAS_OAUTH="" \
  || { cat "$tmp/run-err" >&2; fail "local Keychain error must fall back to miniu"; }
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "miniu " ] || fail "local Keychain error must route fallback to miniu"
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "miniu fallback after Keychain error posts PASS"

# Also when claude auth status preflight fails (loggedIn: false) -> fails fast without running claude -p and falls back to miniu.
run_multi FAKE_LOCAL_CLAUDE_ALLOW=1 FAKE_CLAUDE_AUTH_FAIL=1 \
  CLAUDE_HEADLESS_OAUTH_ENV="$tmp/nonexistent-oauth.env" FAKE_REMOTE_HAS_OAUTH="" \
  || { cat "$tmp/run-err" >&2; fail "local auth preflight failure must fall back to miniu"; }
[ ! -e "$tmp/claude-models" ] || fail "failed auth preflight must not invoke claude -p locally"
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "miniu " ] || fail "failed auth preflight must route fallback to miniu"
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "miniu fallback after auth preflight failure posts PASS"

# Negative guard: a real Review: PASS that quotes 'Not logged in' in prose still posts PASS without triggering auth fallback.
printf 'Review: PASS\nVerified Not logged in error path.\n' > "$tmp/answer"
run_local_oauth CLAUDE_HEADLESS_OAUTH_ENV="$tmp/nonexistent-oauth.env" \
  || { cat "$tmp/run-err" >&2; fail "verdict quoting Not logged in must still post PASS"; }
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "verdict quoting Not logged in posts PASS"

rm -f "$tmp/fleet-multi.json" "$tmp/multi-gate" "$tmp/multi-ssh"
}

parts="gate strong backend fallback rounds carry agents remote_auth headless_auth"
base=$tmp
pids=()
for part in $parts; do
  mkdir "$base/$part"
  cp "$base/gh" "$base/claude" "$base/git" "$base/review-usage-gate" "$base/$part/"
  # set -e stays on in here, so do not call the part from an if, && or ||. The last line proves it ran to the end.
  ( tmp=$base/$part; "part_$part"; echo "part $part done" ) >"$base/$part.log" 2>&1 &
  pids+=($!)
done
failed=0 i=0
for part in $parts; do
  rc=0; wait "${pids[$i]}" || rc=$?
  i=$((i + 1))
  if [ "$rc" -ne 0 ] || [ "$(tail -n 1 "$base/$part.log")" != "part $part done" ]; then
    failed=1; echo "FAILED part $part (exit $rc)"; cat "$base/$part.log"
  fi
done
[ "$failed" -eq 0 ] || exit 1
echo "pr-review tests passed"
