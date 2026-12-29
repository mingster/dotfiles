#!/usr/bin/env bash
# Tests the per-reviewer wall timeout, the shared time budget (#2942), the fallback and the diff-scope FAIL rule of script/pr-review.sh (#2450).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
fail() { echo "FAIL: $1"; exit 1; }
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'F'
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
      *--jq*labels*|*labels*--jq*) if [ -n "${FAKE_ISSUE_LARGE:-}" ]; then echo size:L; else echo P2; fi ;;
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
    elif [[ "$*" == *"/pulls/"*"/files"* ]]; then
      if [ -f "$FAKE/files-json" ]; then cat "$FAKE/files-json"; exit 0; fi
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
cat > "$tmp/bin/git" <<'F'
#!/usr/bin/env bash
if [ "$1" = "patch-id" ] && [ "${2:-}" = "--verbatim" ]; then cat >/dev/null; echo "bbbb 0000"; exit 0; fi
exec /usr/bin/git "$@"
F
# Gate (pick --json, #2534): claude first; after a claude timeout (--failed claude:sonnet) cursor; after cursor times
# out too, claude again, a pair that already failed.
cat > "$tmp/gate" <<'F'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-calls"
say() { printf '{"selected": {"provider": "%s", "model": "%s", "cli_args": ["--model", "%s"]}}\n' "$1" "$2" "$2"; }
[ -z "${FAKE_GATE_EMPTY:-}" ] || exit 1
case "$*" in
  *"--failed cursor:composer-test"*) say claude sonnet ;;
  *"--failed claude:sonnet"*) say cursor composer-test ;;
  *) say claude sonnet ;;
esac
F
# claude sleeps (a slow reviewer with a child process) unless FAKE_CLAUDE_FAST is set.
cat > "$tmp/bin/claude" <<'F'
#!/usr/bin/env bash
if [ "${1:-}" = "auth" ] && [ "${2:-}" = "status" ]; then
  echo "auth-status" >> "$FAKE/claude-auth-calls"
  if [ -n "${FAKE_CLAUDE_AUTH_HANG:-}" ]; then
    sleep 300 &
    echo "$!" >> "$FAKE/sleep-pids"
    wait
    exit 0
  fi
  echo '{"loggedIn":true}'
  exit 0
fi
echo "$*" > "$FAKE/claude-args"
[ -z "${FAKE_CLAUDE_FAST:-}" ] || { printf 'Review: PASS\nok\n'; exit 0; }
[ -z "${FAKE_CLAUDE_SKIP:-}" ] || skip-clock "$FAKE_CLAUDE_SKIP"
[ -z "${FAKE_CLAUDE_MALFORMED:-}" ] || { echo "no verdict"; exit 0; }
[ -z "${FAKE_CLAUDE_LATE:-}" ] || { printf 'Review: PASS\nok\n'; exit 0; }
sleep 300 &
echo "$!" >> "$FAKE/sleep-pids"
wait
F
cat > "$tmp/bin/agent" <<'F'
#!/usr/bin/env bash
echo agent >> "$FAKE/agent-calls"
[ -z "${FAKE_AGENT_SKIP:-}" ] || skip-clock "$FAKE_AGENT_SKIP"
[ -z "${FAKE_AGENT_SLOW:-}" ] || { sleep 300 & echo "$!" >> "$FAKE/sleep-pids"; wait; }
printf 'Review: PASS\nfallback ok\n'
F
# The script reads the time with `date +%s`: skip-clock moves that clock ahead, so 480 s pass in no time.
cat > "$tmp/bin/date" <<'F'
#!/usr/bin/env bash
[ "$*" = +%s ] || exec /bin/date "$@"
echo $(($(/bin/date +%s) + $(cat "$FAKE/clock" 2>/dev/null || echo 0)))
F
cat > "$tmp/bin/skip-clock" <<'F'
#!/usr/bin/env bash
echo $(($(cat "$FAKE/clock" 2>/dev/null || echo 0) + $1)) > "$FAKE/clock.new"
mv "$FAKE/clock.new" "$FAKE/clock"
F
chmod +x "$tmp"/bin/* "$tmp/gate"
# A first run of a fresh script can stall for seconds on a host with an exec scanner: warm every fake up first.
FAKE="$tmp" FAKE_CLAUDE_FAST=1 "$tmp/bin/claude" >/dev/null
FAKE="$tmp" "$tmp/bin/agent" >/dev/null
"$tmp/gate" pick >/dev/null 2>&1 || true
echo web/src/a.ts > "$tmp/files"
echo '[]' > "$tmp/issue-comments.json"
run() {
  rm -f "$tmp/clock" "$tmp/posted" "$tmp/gate-calls" "$tmp/agent-calls" "$tmp/sleep-pids" "$tmp/claude-args"
  FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/gate" AUTHOR_FAMILY=gpt PR_REVIEW_WALL_TIMEOUT_SEC="${WALL-2}" \
    bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/out" 2>&1
}
orphans() {
  [ -s "$tmp/sleep-pids" ] || return 1
  local p
  while read -r p; do kill -0 "$p" 2>/dev/null && return 0; done <"$tmp/sleep-pids"
  return 1
}

part_walls() {
# 1. A slow primary is killed and the next reviewer answers.
run || { cat "$tmp/out"; fail "timeout falls back and exits 0"; }
grep -q "wall timeout" "$tmp/out" || fail "the timeout is logged"
grep -q "falling back" "$tmp/out" || fail "the fallback is logged"
grep -q -- '--failed claude:sonnet' "$tmp/gate-calls" || fail "the re-pick marks the timed-out pair --failed"
[ -s "$tmp/agent-calls" ] || fail "the fallback reviewer ran"
grep -qE "^Review: PASS head=$sha model=composer-test" "$tmp/posted" || fail "the fallback review is posted with its model"
[ -s "$tmp/sleep-pids" ] || fail "the slow reviewer started its child"
! orphans || fail "no orphan sleep after the timeout"

# 2. Every reviewer times out: non-zero, prompt, no orphans, no post.
start=$SECONDS
if FAKE_AGENT_SLOW=1 run; then fail "all timeouts must exit non-zero"; fi
[ $((SECONDS - start)) -lt 30 ] || fail "all timeouts end without hanging"
grep -qE "no cold review|no other reviewer" "$tmp/out" || { cat "$tmp/out"; fail "all timeouts name the reason"; }
[ ! -e "$tmp/posted" ] || fail "all timeouts post no Review"
! orphans || fail "no orphan sleep after all timeouts"

# 3. A fast reviewer is not cut short and posts normally.
FAKE_CLAUDE_FAST=1 WALL=30 run || { cat "$tmp/out"; fail "a fast reviewer passes"; }
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "a fast reviewer posts"
! grep -q "wall timeout" "$tmp/out" || fail "a fast reviewer logs no timeout"

# 4. The prompt reserves FAIL for the PR diff.
grep -qi 'only for defects the PR diff introduces or exposes' "$tmp/claude-args" || fail "prompt has the diff-scope FAIL rule"
grep -qi 'untouched code already on main is a non-blocking note' "$tmp/claude-args" || fail "prompt makes pre-existing defects a note"

}

# 5. #2942: with no PR_REVIEW_WALL_TIMEOUT_SEC a full tree review gets 480 s, and the fallback only what is left of 900.
timing() { # <case> <text>
  [ "$(grep -c review_timing "$tmp/out")" -eq 1 ] || { cat "$tmp/out"; fail "$1: exactly one timing line"; }
  grep review_timing "$tmp/out" | grep -Fq -- "$2" || { cat "$tmp/out"; fail "$1: the timing line has $2"; }
}
part_budget() {
WALL='' FAKE_CLAUDE_SKIP=481 run || { cat "$tmp/out"; fail "a fallback with time left passes"; }
grep -q "claude sonnet hit the 480s wall timeout" "$tmp/out" || fail "a full tree review gets 480 s"
timing "fallback" "attempts=2 timeouts=1 agent=cursor model=composer-test result=pass"
if WALL='' FAKE_CLAUDE_SKIP=481 FAKE_AGENT_SKIP=425 FAKE_AGENT_SLOW=1 run; then fail "a spent budget must exit non-zero"; fi
grep -qE "cursor composer-test hit the 4[01][0-9]s wall timeout" "$tmp/out" || { cat "$tmp/out"; fail "the fallback gets only the time left"; }
grep -q "of the 900s for this review" "$tmp/out" || fail "a spent budget names the reason"
[ ! -e "$tmp/posted" ] || fail "a spent budget posts no Review"
timing "spent budget" "attempts=2 timeouts=2 agent=cursor model=composer-test result=timeout"

}

part_left() {
# No reviewer at all: non-zero, no post, and still one timing line.
if FAKE_GATE_EMPTY=1 run; then fail "no reviewer must exit non-zero"; fi
[ ! -e "$tmp/posted" ] || fail "no reviewer posts nothing"
timing "no reviewer" "attempts=0 timeouts=0 agent=none model=none result=no_reviewer"

# 6. Under 120 s left no new attempt starts, after a timeout and after a malformed answer.
if WALL=800 FAKE_CLAUDE_SKIP=801 run; then fail "under 120 s left must exit non-zero"; fi
[ ! -e "$tmp/agent-calls" ] && [ ! -e "$tmp/posted" ] || fail "under 120 s left starts no fallback and posts nothing"
timing "under 120 s" "attempts=1 timeouts=1 agent=claude model=sonnet result=timeout"
if WALL=890 FAKE_CLAUDE_SKIP=800 FAKE_CLAUDE_MALFORMED=1 run; then fail "a malformed answer under 120 s left must exit non-zero"; fi
[ ! -e "$tmp/posted" ] || fail "a malformed answer posts nothing"
timing "malformed under 120 s" "attempts=1 timeouts=0 agent=claude model=sonnet result=timeout"

}

part_sides() {
# 7. The small checkout gets 300 s.
echo '[{"filename":"web/src/a.ts","additions":1,"deletions":0}]' > "$tmp/files-json"
WALL='' FAKE_CLAUDE_SKIP=301 run || { cat "$tmp/out"; fail "a small checkout fallback passes"; }
grep -q "claude sonnet hit the 300s wall timeout" "$tmp/out" || { cat "$tmp/out"; fail "a small checkout review gets 300 s"; }
timing "small checkout" "checkout=small source=api files=1 lines=1"
rm -f "$tmp/files-json"

# 8. Each side of a dual review (a money path) has its own 900 s: 850 s on the first side leave the second its full limit.
echo web/src/lib/payment/pay.ts > "$tmp/files"
WALL=890 FAKE_CLAUDE_SKIP=850 FAKE_CLAUDE_LATE=1 run || { cat "$tmp/out"; fail "a dual review counts each side alone"; }
timing "dual" "attempts=2 timeouts=0"
}

part_keychain_hang() {
# 9. #3170: on macOS without CLAUDE_CODE_OAUTH_TOKEN, a Keychain hang in claude auth preflight fails fast
# (well under the 60s/480s wall timeout), leaves no orphan child, and falls back to healthy Linux miniu.
cat > "$tmp/keychain-gate" <<'F'
#!/usr/bin/env bash
host="" prev=""
for a in "$@"; do
  [ "$prev" != --host ] || host=$a
  prev=$a
done
if [ -n "$host" ]; then
  if [ "$host" = "miniu" ]; then
    echo '{"selected":{"provider":"claude","model":"sonnet","verdict":"allowed","headroom":50.0,"cli_args":["--model","sonnet"]}}'
    exit 0
  fi
  if [ "$host" = "mac-locked" ]; then
    echo '{"selected":{"provider":"claude","model":"sonnet","verdict":"allowed","headroom":95.0,"cli_args":["--model","sonnet"]}}'
    exit 0
  fi
  echo '{"selected":null}'; exit 3
fi
case "$*" in
  *"--avoid-provider claude"*|*"--failed claude:sonnet"*)
    echo '{"selected":null}'; exit 3 ;;
esac
echo '{"selected":{"provider":"claude","model":"sonnet","verdict":"allowed","headroom":80.0,"cli_args":["--model","sonnet"]}}'
F
cat > "$tmp/keychain-ssh" <<'F'
#!/usr/bin/env bash
host=$5
cmd=$6
case "$cmd" in
  *PR_REVIEW_HEADLESS_OAUTH*)
    echo "PR_REVIEW_HEADLESS_OAUTH=0"
    exit 0
    ;;
esac
echo "$host" >> "$FAKE/ssh-hosts"
cat >/dev/null
printf 'Review: PASS\nRemote %s ok.\n' "$host"
F
chmod +x "$tmp/keychain-gate" "$tmp/keychain-ssh"

echo "Review PR {{PR}}." > "$tmp/short-prompt.txt"
rm -f "$tmp/clock" "$tmp/posted" "$tmp/sleep-pids" "$tmp/claude-args" "$tmp/claude-auth-calls" "$tmp/ssh-hosts"
start=$SECONDS
env -u CLAUDE_CODE_OAUTH_TOKEN \
  FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=fake/o \
  REVIEW_USAGE_GATE="$tmp/keychain-gate" AUTHOR_FAMILY=gemini \
  REVIEW_PROMPT_FILE="$tmp/short-prompt.txt" \
  PR_REVIEW_LOCAL_OS=Darwin PR_REVIEW_THIS_HOST=coord-host PR_REVIEW_CLAUDE_PREFLIGHT_SEC=2 \
  CLAUDE_HEADLESS_OAUTH_ENV="$tmp/no-oauth.env" \
  PR_REVIEW_WALL_TIMEOUT_SEC=60 \
  PR_REVIEW_SSH="$tmp/keychain-ssh" \
  PR_REVIEW_REMOTE_HOSTS="mac-locked miniu" \
  FLEET_WATCH_CONFIG=/nonexistent \
  FAKE_CLAUDE_AUTH_HANG=1 \
  bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/out" 2>&1 || { cat "$tmp/out"; fail "macOS Keychain hang must fail fast and fall back to miniu"; }
elapsed=$((SECONDS - start))
invoke_s=$(sed -nE 's/.*review_timing .* invoke_s=([0-9]+).*/\1/p' "$tmp/out" | tail -n 1)
[ -n "$invoke_s" ] && [ "$invoke_s" -lt 15 ] || { cat "$tmp/out"; fail "macOS Keychain hang invoke_s=${invoke_s:-missing} instead of failing fast under preflight limit"; }
[ "$elapsed" -lt 45 ] || { cat "$tmp/out"; fail "macOS Keychain hang took ${elapsed}s instead of failing fast under 60s wall timeout"; }
! orphans || fail "no orphan sleep after macOS Keychain preflight timeout"
[ "$(tr '\n' ' ' < "$tmp/ssh-hosts")" = "miniu " ] || fail "Keychain hang fallback must route to miniu ahead of mac-locked (got $(cat "$tmp/ssh-hosts" 2>/dev/null || true))"
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "miniu fallback after Keychain hang posts Review PASS"

# 10. #3170: with CLAUDE_CODE_OAUTH_TOKEN in headless-oauth.env, macOS Keychain preflight is bypassed.
printf 'export CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-bypass-preflight-test\n' > "$tmp/oauth.env"
chmod 600 "$tmp/oauth.env"
rm -f "$tmp/clock" "$tmp/posted" "$tmp/sleep-pids" "$tmp/claude-args" "$tmp/claude-auth-calls" "$tmp/ssh-hosts"
env -u CLAUDE_CODE_OAUTH_TOKEN \
  FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=fake/o \
  REVIEW_USAGE_GATE="$tmp/keychain-gate" AUTHOR_FAMILY=gemini \
  REVIEW_PROMPT_FILE="$tmp/short-prompt.txt" \
  PR_REVIEW_LOCAL_OS=Darwin PR_REVIEW_THIS_HOST=coord-host PR_REVIEW_CLAUDE_PREFLIGHT_SEC=2 \
  CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" \
  PR_REVIEW_WALL_TIMEOUT_SEC=60 \
  FLEET_WATCH_CONFIG=/nonexistent \
  FAKE_CLAUDE_AUTH_HANG=1 FAKE_CLAUDE_FAST=1 \
  bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/out" 2>&1 || { cat "$tmp/out"; fail "headless-oauth.env must bypass macOS Keychain preflight"; }
[ ! -e "$tmp/claude-auth-calls" ] || fail "headless-oauth.env must skip claude auth status preflight"
! grep -qF "sk-ant-oat01-bypass-preflight-test" "$tmp/out" || fail "token must never appear in output"
grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted" || fail "local claude with headless-oauth.env posts Review PASS"
}

parts="walls budget left sides keychain_hang"
base=$tmp
pids=()
for part in $parts; do
  mkdir "$base/$part"
  cp -R "$base/bin" "$base/gate" "$base/files" "$base/issue-comments.json" "$base/$part/"
  # set -e stays on in here, so do not call the part from an if, && or ||. The last line proves it ran to the end.
  ( tmp=$base/$part; "part_$part"; echo "part $part done" ) >"$base/$part.log" 2>&1 &
  pids+=($!)
done
failed=0 i=0
for part in $parts; do
  rc=0; wait "${pids[$i]}" || rc=$?
  i=$((i + 1))
  if [ "$rc" -ne 0 ] || [ "$(tail -n 1 "$base/$part.log")" != "part $part done" ]; then
    failed=1; echo "FAILED part $part (exit $rc)"
  fi
  [ "$failed" -eq 0 ] || cat "$base/$part.log"
done
[ "$failed" -eq 0 ] || exit 1
echo "pr-review-timeout tests passed"
