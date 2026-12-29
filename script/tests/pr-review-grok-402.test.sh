#!/usr/bin/env bash
# #2224: a Grok 402 (usage balance exhausted) blocks Grok in the gate and re-picks the cold reviewer.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
fail() { echo "FAIL: $*" >&2; exit 1; }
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
              body_val=$(printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=%s model=%s\n' "${FAKE_BUILDER_AGENT:-claude}" "${FAKE_BUILDER_MODEL:-sonnet}")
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
          *"title,body"*) printf '{"title":"t","body":"Builder: agent=%s model=%s\\n"}' "${FAKE_BUILDER_AGENT:-claude}" "${FAKE_BUILDER_MODEL:-sonnet}" ;;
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
chmod +x "$tmp/gh" "$tmp/git"
echo '[]' > "$tmp/issue-comments.json"
echo web/src/a.ts > "$tmp/files"

# grok answers with the 402 text on stderr; claude answers with a verdict.
cat > "$tmp/grok" <<'F'
#!/usr/bin/env bash
echo grok >> "$FAKE/calls-agent"
echo "Error: 402 Payment Required: usage balance exhausted" >&2
exit 1
F
cat > "$tmp/claude" <<'F'
#!/usr/bin/env bash
echo "claude $*" >> "$FAKE/calls-agent"
printf 'Review: PASS\nok\n'
F
chmod +x "$tmp/grok" "$tmp/claude"

real="$tmp/real"
mkdir -p "$real/script/lib" "$real/bin" "$tmp/nops" "$real/state"
cp "$root/script/pr-review.sh" "$root/script/pr-body-gate.py" "$root/script/check-pr-body-issues.sh" \
  "$root/script/review-prompt.txt" "$root/script/usage-gate.py" "$real/script/"
cp "$root/script/lib/money-paths.sh" "$real/script/lib/"
jq '.pauses = [{"provider":"antigravity","until":"2099-01-01","reason":"test pause"}]' "$root/script/usage-gate.config.json" > "$real/script/usage-gate.config.json"
echo '{"roles":{"reviewer":{"chain":[{"provider":"claude","model":"sonnet","effort":"medium"},{"provider":"antigravity","model":"gemini-4-neon-high"},{"provider":"grok","model":"grok-4.7"}]},"reviewer_strong":{"chain":[{"provider":"claude","model":"fable","effort":"high"},{"provider":"claude","model":"opus","effort":"high"},{"provider":"antigravity","model":"gemini-4-neon-high"},{"provider":"grok","model":"grok-4.7"}]}}}' > "$real/presets.json"
printf '#!/usr/bin/env bash\n' > "$tmp/nops/ps"; chmod +x "$tmp/nops/ps"
cat > "$tmp/orca" <<'F'
#!/usr/bin/env bash
echo '{"ok":true,"result":{"scope":{"source":"all"},"workers":[]}}'
F
chmod +x "$tmp/orca"
jq -n --argjson r "$(( $(date +%s) + 86400 * 3 ))" --arg w "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{seven_day:{used_percentage:20,resets_at:$r},_written_at:$w}' > "$real/state/claude-rate-limits.json"
grok_file="$real/grok-exhausted.json"
echo "{}" > "$real/fleet-pull.json"
gate_env() {
  env USAGE_GATE_PRESETS="$real/presets.json" USAGE_GATE_PROJECT_PRESETS="" USAGE_GATE_ORCA="$tmp/orca" \
    USAGE_GATE_STATE="$real/state" USAGE_GATE_CONFIG="$real/script/usage-gate.config.json" \
    USAGE_GATE_BANNER_FILE="$real/banner.json" USAGE_GATE_GROK_FILE="$grok_file" \
    USAGE_GATE_FLEET_PAUSES=/nonexistent USAGE_GATE_RUNTIME_PAUSES=/nonexistent \
    HOST_TELEMETRY_FILE=/nonexistent FLEET_WATCH_CONFIG=/nonexistent PR_REVIEW_REMOTE_HOSTS="" \
    FLEET_PULL_CONFIG="$real/fleet-pull.json" \
    PATH="$tmp/nops:$tmp:$PATH" FAKE="$tmp" "$@"
}
gate="$real/script/usage-gate.py"

# The gate: a 402 reply is recorded; other text is not.
rm -f "$grok_file"
if echo "gateway 402 ok" | gate_env "$gate" exhausted --agent grok --model grok-4.7 >"$tmp/o" 2>&1; then fail "a bare 402 blocks nothing"; fi
[ ! -e "$grok_file" ] || fail "a bare 402 writes no record"
echo "Error: 402 Payment Required: usage balance exhausted" | gate_env "$gate" exhausted --agent grok --model grok-4.7 >"$tmp/o" 2>&1 \
  || fail "the 402 reply is recorded ($(cat "$tmp/o"))"
[ "$(cat "$tmp/o")" = grok ] || fail "exhausted names grok"
jq -e '.until > now and .until < now + 3700' "$grok_file" >/dev/null || fail "the record lasts one hour"
gate_env "$gate" check --provider grok >"$tmp/o" 2>&1 && fail "check --provider grok is blocked while the record lasts"
grep -q '"verdict": *"blocked"' "$tmp/o" || fail "check reports grok blocked ($(cat "$tmp/o"))"

# pick: a blocked Grok is skipped for builders too, and no other family leaves the tagged Claude fallback.
printf '{"roles":{"fullstack-dev":{"chain":[{"provider":"grok","model":"grok-4.7"},{"provider":"claude","model":"sonnet"}]}}}' > "$real/presets-b.json"
picked=$(USAGE_GATE_PRESETS="$real/presets-b.json" gate_env "$gate" pick --role fullstack-dev 2>/dev/null || true)
[[ "$picked" != *grok* ]] || fail "a live Grok record keeps Grok off the builder pick (got $picked)"
# #3055: even with no Grok block file, automatic pick omits Grok; with Antigravity paused, reviewer falls back to Claude.
rm -f "$grok_file"
picked=$(gate_env "$gate" pick --role reviewer --avoid-family claude --json 2>"$tmp/pick.err") || true
jq -e '[.candidates[] | select(.provider == "grok")] | length == 0' <<<"$picked" >/dev/null \
  || fail "pick omits Grok from automatic reviewer routing (got $picked)"
jq -e '.selected.provider == "claude" and .selected.same_family_fallback == true' <<<"$picked" >/dev/null \
  || fail "pick falls back to a Claude model (got $picked)"
grep -q "same-family-different-model" "$tmp/pick.err" || fail "pick names the fallback on one line"
picked=$(gate_env "$gate" pick --role reviewer --avoid-family claude --avoid-model sonnet --json 2>/dev/null) || true
jq -e '.selected.provider == "claude" and .selected.model == "opus" and .selected.same_family_fallback == true' <<<"$picked" >/dev/null \
  || fail "the fallback never reviews with the builder's model (got $picked)"
picked=$(gate_env "$gate" pick --role reviewer --avoid-family claude --avoid-model opus --json 2>/dev/null) || true
jq -e '.selected.model == "sonnet"' <<<"$picked" >/dev/null || fail "a sonnet fallback is allowed when opus built it (got $picked)"

# pr-review: simulate a gate that picks grok before #3055 (or if re-enabled); grok answers 402,
# the real gate records the 402, pr-review passes --failed grok:grok-4.7, and the re-picked claude review posts.
cat > "$tmp/gate-grok-first" <<'F'
#!/usr/bin/env bash
if [ "${1:-}" = pick ] && [[ " $* " == *" --avoid-family claude "* ]] && [[ " $* " != *" --failed grok:grok-4.7 "* ]]; then
  echo '{"selected":{"provider":"grok","model":"grok-4.7","cli_args":["-m","grok-4.7"]}}'
  exit 0
fi
exec "$REAL_GATE" "$@"
F
chmod +x "$tmp/gate-grok-first"
rm -f "$grok_file" "$tmp/calls-agent" "$tmp/posted"
rc=0
gate_env FAKE_HEAD=$sha GITHUB_REPOSITORY=fake/o REAL_GATE="$gate" REVIEW_USAGE_GATE="$tmp/gate-grok-first" AUTHOR_FAMILY=claude \
  bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/review.out" 2>&1 || rc=$?
cat "$tmp/review.out" | sed 's/^/  | /' >&2
[ "$rc" -eq 0 ] || fail "pr-review exits 0 after the re-pick (rc=$rc)"
[ -e "$grok_file" ] || fail "the 402 is recorded in the gate"
grep -q "re-picking once" "$tmp/review.out" || fail "pr-review re-picks"
[ "$(head -1 "$tmp/calls-agent")" = grok ] || fail "grok ran first"
grep -q '^claude ' "$tmp/calls-agent" || fail "a Claude reviewer ran after the re-pick"
grep -qE "^Review: PASS head=$sha model=" "$tmp/posted" || fail "the re-picked review posts"
echo "pr-review-grok-402: ok"

# An opus build labelled review-strong is reviewed by fable, never by the builder's own model.
echo '{"until": 9999999999}' > "$grok_file"
rm -f "$tmp/calls-agent" "$tmp/posted"
rc=0
gate_env FAKE_HEAD=$sha FAKE_LABEL_STRONG=1 FAKE_BUILDER_MODEL=opus GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$gate" AUTHOR_FAMILY=claude \
  bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/review.out" 2>&1 || rc=$?
[ "$rc" -eq 0 ] || { cat "$tmp/review.out"; fail "an opus build labelled review-strong still gets a review (rc=$rc)"; }
grep -q -- '--model fable' "$tmp/calls-agent" || fail "an opus build is reviewed by fable (got $(cat "$tmp/calls-agent"))"
grep -q -- '--model opus' "$tmp/calls-agent" && fail "an opus build is never reviewed by opus"
# A sonnet build labelled review-strong is raised to opus (#3216: opus ahead of fable by default).
rm -f "$tmp/calls-agent" "$tmp/posted"
gate_env FAKE_HEAD=$sha FAKE_LABEL_STRONG=1 FAKE_BUILDER_MODEL=sonnet GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$gate" AUTHOR_FAMILY=claude \
  bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/review.out" 2>&1 || { cat "$tmp/review.out"; fail "a sonnet build labelled review-strong gets a review"; }
grep -q -- '--model opus' "$tmp/calls-agent" || fail "a sonnet build labelled review-strong is raised to opus (got $(cat "$tmp/calls-agent"))"
echo "pr-review-grok-402 strong: ok"

# #2640: Copilot is retired. With Grok blocked the reviewer never calls a copilot CLI, even one on PATH.
cat > "$tmp/copilot" <<'F'
#!/usr/bin/env bash
echo "copilot $*" >> "$FAKE/calls-agent"
printf 'Review: PASS\nok\n'
F
chmod +x "$tmp/copilot"
echo '{"until": 9999999999}' > "$grok_file"
rm -f "$tmp/calls-agent" "$tmp/posted"
rc=0
gate_env FAKE_HEAD=$sha GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$gate" AUTHOR_FAMILY=claude \
  bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/review.out" 2>&1 || rc=$?
[ "$rc" -eq 0 ] || { cat "$tmp/review.out"; fail "a review posts with Grok blocked (rc=$rc)"; }
grep -q '^copilot ' "$tmp/calls-agent" && fail "Copilot never reviews (got $(cat "$tmp/calls-agent"))"
grep -q '^claude ' "$tmp/calls-agent" || fail "the Claude fallback reviews when Grok is blocked"
echo "pr-review no copilot: ok"
