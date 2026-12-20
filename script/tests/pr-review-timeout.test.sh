#!/usr/bin/env bash
# Tests the per-reviewer wall timeout, the fallback and the diff-scope FAIL rule of script/pr-review.sh (#2450).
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
case "$*" in
  *"--failed cursor:composer-test"*) say claude sonnet ;;
  *"--failed claude:sonnet"*) say cursor composer-test ;;
  *) say claude sonnet ;;
esac
F
# claude sleeps (a slow reviewer with a child process) unless FAKE_CLAUDE_FAST is set.
cat > "$tmp/bin/claude" <<'F'
#!/usr/bin/env bash
echo "$*" > "$FAKE/claude-args"
[ -z "${FAKE_CLAUDE_FAST:-}" ] || { printf 'Review: PASS\nok\n'; exit 0; }
sleep 300 &
echo "$!" >> "$FAKE/sleep-pids"
wait
F
cat > "$tmp/bin/agent" <<'F'
#!/usr/bin/env bash
echo agent >> "$FAKE/agent-calls"
[ -z "${FAKE_AGENT_SLOW:-}" ] || { sleep 300 & echo "$!" >> "$FAKE/sleep-pids"; wait; }
printf 'Review: PASS\nfallback ok\n'
F
chmod +x "$tmp"/bin/* "$tmp/gate"
# A first run of a fresh script can stall for seconds on a host with an exec scanner: warm every fake up first.
FAKE="$tmp" FAKE_CLAUDE_FAST=1 "$tmp/bin/claude" >/dev/null
FAKE="$tmp" "$tmp/bin/agent" >/dev/null
"$tmp/gate" pick >/dev/null 2>&1 || true
echo web/src/a.ts > "$tmp/files"
echo '[]' > "$tmp/issue-comments.json"
run() {
  rm -f "$tmp/posted" "$tmp/gate-calls" "$tmp/agent-calls" "$tmp/sleep-pids" "$tmp/claude-args"
  FAKE="$tmp" FAKE_HEAD=$sha PATH="$tmp/bin:$PATH" GITHUB_REPOSITORY=fake/o \
    REVIEW_USAGE_GATE="$tmp/gate" AUTHOR_FAMILY=gpt PR_REVIEW_WALL_TIMEOUT_SEC="${WALL:-2}" \
    bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/out" 2>&1
}
orphans() {
  [ -s "$tmp/sleep-pids" ] || return 1
  local p
  while read -r p; do kill -0 "$p" 2>/dev/null && return 0; done <"$tmp/sleep-pids"
  return 1
}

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

echo "pr-review-timeout tests passed"
