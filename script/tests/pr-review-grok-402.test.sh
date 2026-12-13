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
      [ -f "$FAKE/files-api-lines" ] && cat "$FAKE/files-api-lines"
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
jq 'del(.pauses)' "$root/script/usage-gate.config.json" > "$real/script/usage-gate.config.json"
echo '{"roles":{"reviewer":{"chain":[{"provider":"claude","model":"sonnet","effort":"medium"},{"provider":"grok","model":"grok-4.7"}]},"reviewer_strong":{"chain":[{"provider":"claude","model":"fable","effort":"high"},{"provider":"claude","model":"opus","effort":"high"},{"provider":"grok","model":"grok-4.7"}]}}}' > "$real/presets.json"
printf '#!/usr/bin/env bash\n' > "$tmp/nops/ps"; chmod +x "$tmp/nops/ps"
cat > "$tmp/orca" <<'F'
#!/usr/bin/env bash
echo '{"ok":true,"result":{"scope":{"source":"all"},"workers":[]}}'
F
chmod +x "$tmp/orca"
jq -n --argjson r "$(( $(date +%s) + 86400 * 3 ))" --arg w "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{seven_day:{used_percentage:20,resets_at:$r},_written_at:$w}' > "$real/state/claude-rate-limits.json"
grok_file="$real/grok-exhausted.json"
copilot_file="$real/state/copilot-blocked.json"
echo "{}" > "$real/fleet-pull.json"  # no copilot_hosts: Copilot is blocked until a case lists this host
gate_env() {
  env USAGE_GATE_PRESETS="$real/presets.json" USAGE_GATE_PROJECT_PRESETS="" USAGE_GATE_ORCA="$tmp/orca" \
    USAGE_GATE_STATE="$real/state" USAGE_GATE_CONFIG="$real/script/usage-gate.config.json" \
    USAGE_GATE_BANNER_FILE="$real/banner.json" USAGE_GATE_GROK_FILE="$grok_file" \
    FLEET_PULL_CONFIG="$real/fleet-pull.json" USAGE_GATE_COPILOT_BLOCK="$copilot_file" \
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
picked=$(gate_env "$gate" pick --role reviewer --avoid-family claude --json 2>"$tmp/pick.err") || true
jq -e '.selected.provider == "claude" and .selected.same_family_fallback == true' <<<"$picked" >/dev/null \
  || fail "pick falls back to a Claude model (got $picked)"
grep -q "same-family-different-model" "$tmp/pick.err" || fail "pick names the fallback on one line"
picked=$(gate_env "$gate" pick --role reviewer --avoid-family claude --avoid-model sonnet --json 2>/dev/null) || true
jq -e '.selected.provider == "claude" and .selected.model == "fable" and .selected.same_family_fallback == true' <<<"$picked" >/dev/null \
  || fail "the fallback never reviews with the builder's model (got $picked)"
picked=$(gate_env "$gate" pick --role reviewer --avoid-family claude --avoid-model opus --json 2>/dev/null) || true
jq -e '.selected.model == "sonnet"' <<<"$picked" >/dev/null || fail "a sonnet fallback is allowed when opus built it (got $picked)"

# pr-review: grok answers 402, the reviewer is re-picked and the claude review posts.
rm -f "$grok_file" "$tmp/calls-agent" "$tmp/posted"
rc=0
gate_env FAKE_HEAD=$sha GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$gate" AUTHOR_FAMILY=claude \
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
# A sonnet build labelled review-strong is still raised to fable.
rm -f "$tmp/calls-agent" "$tmp/posted"
gate_env FAKE_HEAD=$sha FAKE_LABEL_STRONG=1 FAKE_BUILDER_MODEL=sonnet GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$gate" AUTHOR_FAMILY=claude \
  bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/review.out" 2>&1 || { cat "$tmp/review.out"; fail "a sonnet build labelled review-strong gets a review"; }
grep -q -- '--model fable' "$tmp/calls-agent" || fail "a sonnet build labelled review-strong is raised to fable (got $(cat "$tmp/calls-agent"))"
echo "pr-review-grok-402 strong: ok"

# #2237: Copilot reviews when Grok is blocked and this host is in copilot_hosts. FAKE_COPILOT picks its reply.
cat > "$tmp/copilot" <<'F'
#!/usr/bin/env bash
echo "copilot $*" >> "$FAKE/calls-agent"
case "${FAKE_COPILOT:-pass}" in
  pass) printf 'Review: PASS\nok\n' ;;
  credits) echo "Error: you are out of credits for this month" >&2; exit 1 ;;
esac
F
chmod +x "$tmp/copilot"
jq -n --arg h "$(hostname -s)" '{copilot_hosts: [$h]}' > "$real/fleet-pull.json"
echo '{"until": 9999999999}' > "$grok_file"
copilot_review() {
  rm -f "$tmp/calls-agent" "$tmp/posted"
  rc=0
  gate_env FAKE_HEAD=$sha GITHUB_REPOSITORY=fake/o REVIEW_USAGE_GATE="$gate" AUTHOR_FAMILY=claude "$@" \
    bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/review.out" 2>&1 || rc=$?
}

rm -f "$copilot_file"
copilot_review
[ "$rc" -eq 0 ] || { cat "$tmp/review.out"; fail "a Copilot review posts (rc=$rc)"; }
grep -q -- '--model gpt-6-luna --allow-tool=read' "$tmp/calls-agent" || fail "Copilot reviews with gpt-6-luna (got $(cat "$tmp/calls-agent"))"
grep -q -- '--deny-tool=shell --deny-tool=write' "$tmp/calls-agent" || fail "Copilot runs read only"
grep -qE -- '--allow-all|--yolo' "$tmp/calls-agent" && fail "Copilot never gets --allow-all or --yolo"
grep -qE "^Review: PASS head=$sha model=gpt-6-luna" "$tmp/posted" || fail "the Copilot review posts with model=gpt-6-luna"
echo "pr-review copilot: ok"

# Out of credit: the gate records a block, the reviewer re-picks once, and Copilot is not picked again.
rm -f "$copilot_file"
copilot_review FAKE_COPILOT=credits
[ "$rc" -eq 0 ] || { cat "$tmp/review.out"; fail "a review posts after the Copilot block (rc=$rc)"; }
jq -e '.until > now' "$copilot_file" >/dev/null || fail "the out of credit reply is recorded"
grep -q "re-picking once" "$tmp/review.out" || fail "pr-review re-picks after Copilot runs out of credit"
[ "$(grep -c '^copilot ' "$tmp/calls-agent")" -eq 1 ] || fail "Copilot runs once (got $(cat "$tmp/calls-agent"))"
grep -q '^claude ' "$tmp/calls-agent" || fail "the Claude fallback reviews after the re-pick"
echo "pr-review copilot credits: ok"

# The record step fails: pr-review says Copilot is blocked and why, and posts nothing.
rm -f "$copilot_file"
locked="$real/locked"; mkdir -p "$locked"; chmod 555 "$locked"
copilot_review FAKE_COPILOT=credits USAGE_GATE_COPILOT_BLOCK="$locked/copilot-blocked.json"
chmod 755 "$locked"
[ "$rc" -ne 0 ] || fail "a failed record is not a review"
grep -q "copilot blocked: could not record the copilot block (exit 2)" "$tmp/review.out" || { cat "$tmp/review.out"; fail "pr-review names why Copilot is blocked"; }
[ ! -e "$tmp/posted" ] || fail "nothing posts when the record fails"
echo "pr-review copilot record failure: ok"
