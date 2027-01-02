#!/usr/bin/env bash
# Tests that script/pr-review.sh retries a failed headless-oauth.env claude call once with the default login (#3447).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=script/tests/lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
tok=sk-ant-oat01-fallback-secret-777
ambient=sk-ant-oat01-ambient-secret-888
fail() { echo "FAIL: $1"; cat "$tmp/out" "$tmp/err" 2>/dev/null || true; exit 1; }
mkdir -p "$tmp/bin" "$tmp/home/.claude"

cat > "$tmp/bin/gh" <<'F'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "repo "*) echo fake/o ;;
  "pr view")
    case "$*" in
      *comments*) echo '[]' ;;
      *"--json headRefOid,headRefName,state,title,body,labels,closingIssuesReferences,commits"*)
        jq -nc --arg oid "$FAKE_HEAD" '{headRefOid:$oid,headRefName:"feat-x",state:"OPEN",title:"t",
          body:"## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=claude model=sonnet\n",labels:[],closingIssuesReferences:[{number:41}],commits:[]}' ;;
      *state*) printf '{"headRefOid":"%s","headRefName":"feat-x","state":"OPEN"}' "$FAKE_HEAD" ;;
      *headRefOid*) echo "$FAKE_HEAD" ;;
      *closingIssuesReferences*) echo 41 ;;
      *) echo '{}' ;;
    esac ;;
  "pr diff") case "$*" in *name-only*) echo web/src/a.ts ;; *) echo diff ;; esac ;;
  "pr comment") cp "${@: -1}" "$FAKE/posted" ;;
  "issue "*) case "$*" in *labels*) echo P2 ;; *) echo "issue 41" ;; esac ;;
  "api user") echo reviewer ;;
  "api "*)
    case "$*" in
      */statuses/*) ;;
      */issues/*/comments*) echo '[]' ;;
      */pulls/*/files*) echo '[{"filename":"web/src/a.ts"}]' ;;
      *) tar -czf - -T /dev/null ;;
    esac ;;
esac
F
cat > "$tmp/bin/git" <<'F'
#!/usr/bin/env bash
if [ "$1" = patch-id ]; then cat >/dev/null; echo "bbbb 0000"; exit 0; fi
exec /usr/bin/git "$@"
F
# The script reads the time with `date +%s`; a fake claude can move that clock ahead.
cat > "$tmp/bin/date" <<'F'
#!/usr/bin/env bash
[ "$*" = +%s ] || exec /bin/date "$@"
echo $(($(/bin/date +%s) + $(cat "$FAKE/clock" 2>/dev/null || echo 0)))
F
# With a token: FAKE_TOKEN_MODE. Without one (the default login): FAKE_DEFAULT_MODE. Each call logs the token it saw.
cat > "$tmp/bin/claude" <<'F'
#!/usr/bin/env bash
seen=${CLAUDE_CODE_OAUTH_TOKEN:-none}
if [ "${1:-} ${2:-}" = "auth status" ]; then
  echo "$seen" >> "$FAKE/auth-calls"
  case "${FAKE_AUTH:-ok}" in
    ok) echo '{"loggedIn":true}' ;;
    locked) echo '{"loggedIn":false}'; exit 1 ;;
    hang) exec sleep 300 ;;
  esac
  exit 0
fi
echo "$seen" >> "$FAKE/claude-calls"
echo "$*" | sed -nE 's/.*--model ([a-z]+).*/\1/p' >> "$FAKE/claude-models"
mode=${FAKE_DEFAULT_MODE:-pass}
[ "$seen" = none ] || mode=${FAKE_TOKEN_MODE:-pass}
case "$mode" in
  pass) printf 'Review: PASS\nLooks good.\n' ;;
  limit) echo "You've hit your weekly limit for $seen"; echo "debug: token=$seen" >&2; exit 1 ;;
  login) echo "Not logged in · Please run /login"; exit 0 ;;
  crash) echo "stream closed for $seen" >&2; exit 1 ;;
  late) echo 100 > "$FAKE/clock"; echo "stream closed" >&2; exit 1 ;;
  refuse-sonnet) case "$*" in *"--model sonnet"*) echo "refused: sonnet" >&2; exit 1 ;; *) printf 'Review: PASS\nLooks good.\n' ;; esac ;;
  verdict) printf 'Review: FAIL\nClass: mechanical\nA real finding about a weekly limit.\n'; exit 1 ;;
  quoted-login)
    cat <<'EOF'
I read script/pr-review.sh and traced the sign-in handling path carefully.
When claude is signed out it prints "not logged in" or "Not logged in · Please run /login".
The diff updates that branch so a review that only quotes "not logged in" is not misclassified as an auth failure.
All existing checks and token redaction paths still look sound and no blockers were found in the change.
EOF
    exit 0 ;;
  login-err) echo "Not logged in · Please run /login"; exit 1 ;;
  keychain) echo "SecKeychainCopySettings: User interaction is not allowed." >&2; exit 1 ;;
esac
F
cat > "$tmp/gate" <<'F'
#!/usr/bin/env bash
case "$*" in
  *"--avoid-provider claude"* | *--host*) ;;
  *"--failed claude:sonnet"*)
    [ -z "${FAKE_SECOND_PICK:-}" ] || { echo '{"selected":{"provider":"claude","model":"opus","verdict":"allowed","headroom":80.0,"cli_args":["--model","opus"]}}'; exit 0; } ;;
esac
case "$*" in *"--failed claude:sonnet"* | *"--avoid-provider claude"* | *--host*) echo '{"selected":null}'; exit 3 ;; esac
echo '{"selected":{"provider":"claude","model":"sonnet","verdict":"allowed","headroom":80.0,"cli_args":["--model","sonnet"]}}'
F
printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 1\n' > "$tmp/ssh"
chmod +x "$tmp"/bin/* "$tmp/gate" "$tmp/ssh"
echo "Review PR {{PR}}." > "$tmp/prompt.txt"
printf 'export CLAUDE_CODE_OAUTH_TOKEN=%s\n' "$tok" > "$tmp/oauth.env"
chmod 600 "$tmp/oauth.env"
cp -p "$tmp/oauth.env" "$tmp/home/.claude/headless-oauth.env"

run() { # [VAR=value...]; sets rc
  rc=0
  rm -f "$tmp/posted" "$tmp/claude-calls" "$tmp/claude-models" "$tmp/auth-calls" "$tmp/clock"
  env -u CLAUDE_CODE_OAUTH_TOKEN -u CLAUDE_HEADLESS_OAUTH_ENV \
    HOME="$tmp/home" FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/gate" AUTHOR_FAMILY=gemini REVIEW_PROMPT_FILE="$tmp/prompt.txt" \
    PR_REVIEW_LOCAL_OS=Darwin PR_REVIEW_THIS_HOST=coord-host PR_REVIEW_CLAUDE_PREFLIGHT_SEC=2 \
    PR_REVIEW_WALL_TIMEOUT_SEC=60 PR_REVIEW_SSH="$tmp/ssh" FLEET_WATCH_CONFIG=/nonexistent "$@" \
    bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/out" 2>"$tmp/err" || rc=$?
  local f
  for f in out err posted; do
    [ ! -e "$tmp/$f" ] || ! grep -qF -e "$tok" -e "$ambient" "$tmp/$f" || fail "a token value leaked into $f"
  done
}
calls() { [ ! -e "$tmp/$1" ] || tr '\n' ' ' < "$tmp/$1"; }
passed() { [ "$rc" -eq 0 ] && grep -qE "^Review: PASS head=$sha model=sonnet" "$tmp/posted"; }

# 1. The token's account is out of quota: the default login reviews, after the Keychain preflight.
# Both ways to name the file work, and an exported token never reaches the retry or its preflight.
for src in "CLAUDE_HEADLESS_OAUTH_ENV=$tmp/oauth.env" "FAKE_SRC=default-path"; do
  run "$src" FAKE_TOKEN_MODE=limit
  passed || fail "a limited token must fall back to the default login ($src)"
  [ "$(calls claude-calls)" = "$tok none " ] || fail "want one token call then one default call ($src), got: $(calls claude-calls)"
  [ "$(calls auth-calls)" = "none " ] || fail "the Keychain preflight must run once without a token ($src)"
  grep -q "headless-oauth.env.*weekly limit.*\[redacted\]" "$tmp/err" || fail "the redacted reason must be logged ($src)"
  ! grep -q "weekly limit" "$tmp/posted" || fail "the failed attempt must not reach the posted review ($src)"
done
run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" CLAUDE_CODE_OAUTH_TOKEN="$ambient" FAKE_TOKEN_MODE=limit
passed || fail "an exported token must not block the fallback"
[ "$(calls claude-calls)$(calls auth-calls)" = "$tok none none " ] || fail "an exported token must not reach the retry or its preflight"

# 2. Other failures without a verdict fall back too: a login error (even with exit 0) and an unknown quick failure.
for mode in login crash; do
  run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" FAKE_TOKEN_MODE=$mode
  passed || fail "token failure '$mode' must fall back to the default login"
  [ "$(calls claude-calls)" = "$tok none " ] || fail "token failure '$mode' must retry exactly once"
done

# 3. No retry when the token works, when the failed call still gave a verdict, or when the token is not from the file.
run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env"
passed && [ "$(calls claude-calls)" = "$tok " ] && [ ! -e "$tmp/auth-calls" ] || fail "a working token needs no retry or preflight"
run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" FAKE_TOKEN_MODE=verdict
[ "$(calls claude-calls)" = "$tok " ] || fail "an answer with a verdict must not be retried"
run CLAUDE_CODE_OAUTH_TOKEN="$ambient" FAKE_TOKEN_MODE=limit
[ "$rc" -ne 0 ] && [ "$(calls claude-calls)" = "$ambient " ] || fail "a token from the environment must not be retried"

run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" FAKE_TOKEN_MODE=late PR_REVIEW_WALL_TIMEOUT_SEC=300
[ "$rc" -ne 0 ] && [ "$(calls claude-calls)" = "$tok " ] || fail "an unknown failure after a long run must not be retried"

# 4. Both logins fail: a clean failure that names the default login's reason, and nothing posted.
run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" FAKE_TOKEN_MODE=limit FAKE_DEFAULT_MODE=limit
[ "$rc" -ne 0 ] && [ ! -e "$tmp/posted" ] || fail "two failed logins must fail without a review"
[ "$(calls claude-calls)" = "$tok none " ] || fail "two failed logins must stop after one retry"
grep -q "local claude failed (exit 1): .*weekly limit" "$tmp/err" || fail "the default login's reason must be logged"

# 5. A locked or hanging Keychain skips the retry in bounded time (exit 76 path).
for auth in locked hang; do
  start=$SECONDS
  run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" FAKE_TOKEN_MODE=limit FAKE_AUTH=$auth
  [ "$rc" -ne 0 ] && [ ! -e "$tmp/posted" ] || fail "Keychain $auth must fail without a review"
  [ "$(calls claude-calls)" = "$tok " ] || fail "Keychain $auth must not start the default login"
  grep -q "failed auth/Keychain check" "$tmp/err" || fail "Keychain $auth must take the exit 76 path"
  [ $((SECONDS - start)) -lt 45 ] || fail "Keychain $auth took $((SECONDS - start))s"
done

# 6. The token works but the model refuses, and there is no default login: the next local model still runs with the token.
for how in FAKE_AUTH=locked FAKE_DEFAULT_MODE=login; do
  run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" FAKE_TOKEN_MODE=refuse-sonnet FAKE_SECOND_PICK=1 "$how"
  [ "$rc" -eq 0 ] && grep -qE "^Review: PASS head=$sha model=opus" "$tmp/posted" \
    || fail "a refusal with a working token must leave local claude usable ($how)"
  [ "$(tail -n 1 "$tmp/claude-calls") $(tail -n 1 "$tmp/claude-models")" = "$tok opus" ] || fail "opus must run with the token ($how)"
done

# 7. #3588: a long answer that only quotes "not logged in" with no verdict line is reported as malformed, not a sign-in error.
run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/missing.env" FAKE_DEFAULT_MODE=quoted-login
[ "$rc" -ne 0 ] && [ ! -e "$tmp/posted" ] || fail "quoted-login answer without verdict must fail without posting"
grep -q "malformed review answer" "$tmp/err" || fail "quoted-login answer must be reported as malformed review answer"
! grep -qi "failed auth" "$tmp/err" || fail "quoted-login answer must not be reported as an auth failure"
[ "$(calls claude-calls)" = "none none " ] || fail "quoted-login answer must retry once as malformed, got: $(calls claude-calls)"

run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/oauth.env" FAKE_TOKEN_MODE=quoted-login
[ "$rc" -ne 0 ] && [ ! -e "$tmp/posted" ] || fail "quoted-login answer with token must fail without posting"
grep -q "malformed review answer" "$tmp/err" || fail "quoted-login answer with token must be reported as malformed review answer"
! grep -qi "failed auth" "$tmp/err" || fail "quoted-login answer with token must not be reported as an auth failure"
[ "$(calls claude-calls)" = "$tok $tok " ] || fail "quoted-login answer with token must retry once with the same token, got: $(calls claude-calls)"

# 8. #3588 negative path: real sign-in and Keychain errors are still reported as auth failures, not malformed answers.
for mode in login login-err keychain; do
  run CLAUDE_HEADLESS_OAUTH_ENV="$tmp/missing.env" FAKE_DEFAULT_MODE=$mode
  [ "$rc" -ne 0 ] && [ ! -e "$tmp/posted" ] || fail "real auth error '$mode' must fail without posting"
  grep -q "failed auth/Keychain check" "$tmp/err" || fail "real auth error '$mode' must report auth failure"
  ! grep -q "malformed review answer" "$tmp/err" || fail "real auth error '$mode' must not report malformed review answer"
  [ "$(calls claude-calls)" = "none " ] || fail "real auth error '$mode' must not retry as malformed, got: $(calls claude-calls)"
done
echo "pr-review-oauth-fallback tests passed"
