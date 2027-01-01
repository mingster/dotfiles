#!/usr/bin/env bash
# Tests for #2750 optimizations in script/pr-review.sh and script/usage-gate.py:
#   1. Cross-family direct pick for Strong / size:M backend PRs with a Gemini builder (including CRLF bodies)
#   2. Tier-by-risk model selection (reviewer_light vs reviewer vs reviewer_strong, protected paths regardless of size)
#   3. Prominent incremental re-review on Round 2+ when incr.patch < 50 changed lines and <= 32 KB
#   4. Single gh pr view fetch into pr.json (plus cached gh pr diff reuse and gate_conf cleanup on failure)
#   5. Sparse changed-file checkout for small safe diffs with full tarball fallback
#   6. Paginated >30 files JSON, FILES_LIMIT fail-closed, and empty names fail-closed
#   7. Full tree from a local clone, GitHub as fallback, the scope rule and the review_timing line (#2942)
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
# shellcheck source=lib/git-identity.sh
. "$here/lib/git-identity.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

sha=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
h_prev=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
pass=0

ok() {
  echo "ok   $1"
  pass=$((pass + 1))
}

fail() {
  echo "FAIL $1" >&2
  exit 1
}

# Build a clean fake gh and agent bin directory.
mkdir -p "$tmp/bin" "$tmp/nops"
printf '#!/usr/bin/env bash\n' > "$tmp/nops/ps"
chmod +x "$tmp/nops/ps"

cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/calls"
case "$1" in
  repo)
    echo "fake/o"
    ;;
  pr)
    case "$2" in
      view)
        echo "$*" >> "$FAKE/pr-view-calls"
        default_closing='[{"number":41}]'
        jq -nc \
          --arg oid "${FAKE_HEAD}" \
          --arg ref "${FAKE_HEAD_REF:-feat-x}" \
          --arg state "${FAKE_PR_STATE:-OPEN}" \
          --arg title "${FAKE_PR_TITLE:-perf: test}" \
          --arg body "$(cat "$FAKE/pr-body")" \
          --argjson labels "${FAKE_LABELS_JSON:-[]}" \
          --argjson closing "${FAKE_CLOSING_JSON:-$default_closing}" \
          --argjson commits "${FAKE_COMMITS_JSON:-[]}" \
          '{headRefOid:$oid,headRefName:$ref,state:$state,title:$title,body:$body,labels:$labels,closingIssuesReferences:$closing,commits:$commits}'
        ;;
      diff)
        echo "$*" >> "$FAKE/pr-diff-calls"
        if [ "${FAKE_DIFF_FAIL:-0}" = "1" ]; then
          echo "HTTP 500: diff failed" >&2
          exit 1
        fi
        case "$*" in
          *name-only*) cat "$FAKE/files" ;;
          *) cat "$FAKE/diff-patch" ;;
        esac
        ;;
      comment)
        cp "${@: -1}" "$FAKE/posted"
        ;;
      edit)
        ;;
    esac
    ;;
  issue)
    case "$*" in
      *"--json labels,body"*)
        if [ -f "$FAKE/issue-json" ]; then cat "$FAKE/issue-json"; else echo '{"labels":[{"name":"P2"}],"body":"## Task\nDo it.\n"}'; fi
        ;;
      *--jq*labels*|*labels*--jq*)
        echo "${FAKE_ISSUE_LABEL:-P2}"
        ;;
      *)
        echo '{"number":41,"title":"t","body":"issue body"}'
        ;;
    esac
    ;;
  api)
    if [[ "$2" == "user" ]]; then
      echo "${FAKE_LOGIN:-reviewer}"
    elif [[ "$*" == *"/issues/"*"/comments"* ]]; then
      [ -f "$FAKE/issue-comments.json" ] && cat "$FAKE/issue-comments.json" || echo "[]"
    elif [[ "$*" == *"/pulls/"*"/files"* ]]; then
      [ -f "$FAKE/files-json" ] && cat "$FAKE/files-json" || echo "[]"
    elif [[ "$*" == *"/compare/"* ]]; then
      case "$*" in
        *--jq*) echo "${FAKE_COMPARE_STATUS:-ahead}" ;;
        *) cat "$FAKE/incr-patch" ;;
      esac
    elif [[ "$*" == *"/contents/.agents/head-checks.conf"* ]]; then
      echo "HTTP 404: Not Found" >&2
      exit 1
    elif [[ "$*" == *"/contents/"* ]]; then
      echo "$*" >> "$FAKE/content-calls"
      path=${2#repos/fake/o/contents/}
      path=${path%%\?*}
      case " ${FAKE_CONTENT_404:-} " in
        *" $path "*)
          echo "HTTP 404: Not Found" >&2
          exit 1
          ;;
      esac
      case " ${FAKE_CONTENT_500:-} " in
        *" $path "*)
          echo "HTTP 500: Internal Server Error" >&2
          exit 1
          ;;
      esac
      printf 'content-of-%s\n' "$path"
    elif [[ "$*" == *"/tarball/"* ]]; then
      echo "$*" >> "$FAKE/tarball-calls"
      [ -z "${FAKE_TARBALL_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
      mkdir -p "$FAKE/tar-src/repo-head"
      echo "from-tarball" > "$FAKE/tar-src/repo-head/TARBALL_MARKER"
      tar -czf - -C "$FAKE/tar-src" repo-head
      rm -rf "$FAKE/tar-src"
    elif [[ "$*" == *"/statuses/"* ]]; then
      echo "$*" >> "$FAKE/status-calls"
    else
      echo "unexpected gh api call: $*" >&2
      exit 1
    fi
    ;;
esac
EOF
chmod +x "$tmp/bin/gh"

cat > "$tmp/bin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE/agent-argv"
cat "$FAKE/agent-argv" | tr '\n' ' ' > "$FAKE/agent-args"
prev=""
prompt=""
for a in "$@"; do
  if [ "$prev" = "-p" ]; then prompt=$a; fi
  prev=$a
done
printf '%s' "$prompt" > "$FAKE/seen-prompt"
echo "claude" >> "$FAKE/agent-kind"
ls -A head > "$FAKE/seen-head-files" 2>/dev/null || : > "$FAKE/seen-head-files"
[ -f head/src/lib/new.ts ] && cp head/src/lib/new.ts "$FAKE/seen-new-ts" || true
[ -f head/AGENTS.md ] && cat head/AGENTS.md > "$FAKE/seen-agents-md" || true
[ -f head/TARBALL_MARKER ] && echo 1 > "$FAKE/seen-tarball" || true
rm -rf "$FAKE/seen-tree"
cp -R head "$FAKE/seen-tree"
[ -f prior-fails.md ] && cp prior-fails.md "$FAKE/seen-prior-fails" || true
[ -f incr.patch ] && cp incr.patch "$FAKE/seen-incr" || true
[ -f pr.json ] && cp pr.json "$FAKE/seen-pr-json" || true
answer=${FAKE_ANSWER:-'Review: PASS\nok\n'}
printf '%b' "$answer"
EOF
chmod +x "$tmp/bin/claude"

cat > "$tmp/bin/fake-gate" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE/gate-log"
if [ -n "${FAKE_GATE_DELEGATE:-}" ]; then
  exec "$FAKE_GATE_DELEGATE" "$@"
fi
p=${FAKE_GATE_AGENT:-claude}
m=${FAKE_GATE_MODEL:-sonnet}
jq -nc --arg p "$p" --arg m "$m" \
  '{selected:{provider:$p,model:$m,cli_args:["--model",$m]}}'
EOF
chmod +x "$tmp/bin/fake-gate"

# Real usage-gate setup in isolated dir (no real quota server or claude pause bleed).
real="$tmp/real"
mkdir -p "$real/script/lib" "$real/bin" "$real/state"
cp "$root/script/usage-gate.py" "$root/script/pr-review.sh" "$root/script/pr-body-gate.py" \
  "$root/script/check-pr-body-issues.sh" "$root/script/review-prompt.txt" "$root/script/pr-tier.py" \
  "$root/script/fleet-watch.py" "$real/script/"
cp "$root/script/lib/money-paths.sh" "$real/script/lib/"
cp "$root/.orca/presets.json" "$real/presets.json"
cat > "$real/bin/agy" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = models ]; then
  printf 'gemini-helium-high\ngemini-4-neon-high\nclaude-opus-5-5-high\nclaude-sonnet-5-5-high\n'
  exit 0
fi
prev=""
model=""
prompt=""
for a in "$@"; do
  [ "$prev" != "--model" ] || model=$a
  [ "$prev" != "-p" ] || prompt=$a
  prev=$a
done
echo "$model" >> "$FAKE/agy-models"
printf '%s' "$prompt" > "$FAKE/seen-prompt"
echo "antigravity" >> "$FAKE/agent-kind"
ls -A head > "$FAKE/seen-head-files" 2>/dev/null || : > "$FAKE/seen-head-files"
[ -f head/TARBALL_MARKER ] && echo 1 > "$FAKE/seen-tarball" || true
printf 'Review: PASS\nok\n'
EOF
chmod +x "$real/bin/agy"
cp "$real/bin/agy" "$tmp/bin/agy"

# Provide a valid fresh Claude reading (paused or unpaused depending on config).
now=$(date +%s)
printf '{"seven_day":{"used_percentage":10,"resets_at":%s},"_written_at":%s}\n' "$((now + 86400))" "$now" \
  > "$real/state/claude-rate-limits.json"
jq 'del(.pauses)' "$root/script/usage-gate.config.json" > "$real/config-open.json"
jq '.pauses = [{"provider":"claude","until":"2099-01-01","reason":"test pause"}]' "$root/script/usage-gate.config.json" \
  > "$real/config-claude-paused.json"

reset_fake() {
  rm -rf "$tmp/seen-tree"
  rm -f "$tmp/calls" "$tmp/pr-view-calls" "$tmp/pr-diff-calls" "$tmp/content-calls" "$tmp/tarball-calls" \
    "$tmp/status-calls" "$tmp/posted" "$tmp/gate-log" "$tmp/agent-argv" "$tmp/agent-args" "$tmp/agent-kind" \
    "$tmp/agy-models" "$tmp/seen-prompt" "$tmp/seen-head-files" "$tmp/seen-agents-md" "$tmp/seen-tarball" \
    "$tmp/seen-prior-fails" "$tmp/seen-incr" "$tmp/seen-pr-json" "$tmp/seen-new-ts" "$tmp/run-err" "$tmp/run-out" \
    "$tmp/issue-json" "$tmp/files-json" "$tmp/issue-comments.json" "$tmp/incr-patch"
  echo "[]" > "$tmp/issue-comments.json"
  printf '## Self-check\n```\nbash script/tests/pr-review-opt.test.sh\n```\n1 passed\n\nCloses #41\nBuilder: agent=claude model=sonnet\n' > "$tmp/pr-body"
  printf 'src/lib/calc.ts\n' > "$tmp/files"
  printf 'diff --git a/src/lib/calc.ts b/src/lib/calc.ts\n--- a/src/lib/calc.ts\n+++ b/src/lib/calc.ts\n@@ -1 +1,2 @@\n+export const x = 1;\n' > "$tmp/diff-patch"
}

run_pr_review() {
  env -u AUTHOR_FAMILY \
    FAKE="$tmp" \
    FAKE_HEAD="$sha" \
    GITHUB_REPOSITORY="fake/o" \
    REVIEW_USAGE_GATE="${GATE_BIN:-$tmp/bin/fake-gate}" \
    PATH="$tmp/nops:$tmp/bin:$PATH" \
    "$@" \
    bash "$root/script/pr-review.sh" 7 "$sha" >"$tmp/run-out" 2>"$tmp/run-err"
}

run_real_gate() {
  local cfg=$1
  shift
  env \
    USAGE_GATE_PRESETS="$real/presets.json" \
    USAGE_GATE_PROJECT_PRESETS="" \
    USAGE_GATE_ORCA="${FAKE_ORCA:-false}" \
    USAGE_GATE_STATE="$real/state" \
    USAGE_GATE_CONFIG="$cfg" \
    USAGE_GATE_BANNER_FILE="$tmp/nonexistent-banner.json" \
    USAGE_GATE_GROK_FILE="$tmp/nonexistent-grok.json" \
    USAGE_GATE_FLEET_PAUSES=/nonexistent \
    USAGE_GATE_RUNTIME_PAUSES=/nonexistent \
    HOST_TELEMETRY_FILE=/nonexistent \
    FLEET_PULL_CONFIG=/nonexistent \
    PATH="$tmp/nops:$tmp/bin:$PATH" \
    python3 "$real/script/usage-gate.py" "$@"
}

# The sections run side by side, each on its own copy of the fakes.
part_pick() {
# 1. Cross-family direct pick via usage-gate.py (#2750, #2790):
#    - With direct Claude paused and no grok CLI on PATH, reviewer_strong --avoid-family gemini falls back to antigravity:claude-opus-5-5-high.
picked_json=$(run_real_gate "$real/config-claude-paused.json" pick --role reviewer_strong --avoid-family gemini --json || true)
picked_pair=$(jq -r 'if .selected then "\(.selected.provider):\(.selected.model)" else "NONE" end' <<<"$picked_json")
[ "$picked_pair" = "antigravity:claude-opus-5-5-high" ] || fail "1a: expected antigravity:claude-opus-5-5-high for reviewer_strong avoid=gemini with claude paused and no grok CLI, got $picked_pair"
ok "1a: usage-gate picks antigravity:claude-opus-5-5-high as last resort when direct Claude paused and Grok unavailable"

# 1a-grok (#3055). With direct Claude paused and grok CLI + Orca worker list available (0 live grok workers),
#          Grok is still omitted from automatic pick chains, so reviewer_strong --avoid-family gemini picks
#          antigravity:claude-opus-5-5-high and never offers grok.
cat > "$tmp/bin/grok" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$tmp/bin/grok"
cat > "$tmp/bin/fake-orca" <<'EOF'
#!/usr/bin/env bash
printf '{"ok":true,"result":{"scope":{"source":"all"},"workers":[]}}\n'
EOF
chmod +x "$tmp/bin/fake-orca"
"$tmp/bin/fake-orca" >/dev/null # macOS scans a new file on its first run, which can outlast the 5 s worker-list timeout
picked_grok_json=$(FAKE_ORCA="$tmp/bin/fake-orca" run_real_gate "$real/config-claude-paused.json" pick --role reviewer_strong --avoid-family gemini --json || true)
# 1a-grok-home (#2882). A live Grok cooldown in HOME must not leak into check --provider grok when USAGE_GATE_GROK_FILE overrides it.
mkdir -p "$tmp/cooldown-home/.claude/state"
printf '{"until": %s, "reason": "402"}\n' "$((now + 3600))" > "$tmp/cooldown-home/.claude/state/grok-exhausted.json"
check_home_json=$(export HOME="$tmp/cooldown-home"; FAKE_ORCA="$tmp/bin/fake-orca" run_real_gate "$real/config-open.json" check --provider grok || true)
rm -f "$tmp/bin/grok" "$tmp/bin/fake-orca"
picked_grok_pair=$(jq -r 'if .selected then "\(.selected.provider):\(.selected.model)" else "NONE" end' <<<"$picked_grok_json")
[ "$picked_grok_pair" = "antigravity:claude-opus-5-5-high" ] || fail "1a-grok: expected antigravity:claude-opus-5-5-high with Grok omitted (#3055), got $picked_grok_pair"
grok_cand_count=$(jq -r '[.candidates[] | select(.provider=="grok")] | length' <<<"$picked_grok_json")
[ "$grok_cand_count" = "0" ] || fail "1a-grok: grok must be omitted from automatic pick candidates (#3055), got $grok_cand_count"
ok "1a-grok: usage-gate omits Grok and picks antigravity:claude-opus-5-5-high for Strong Gemini PR when direct Claude paused (#3055)"
check_home_verdict=$(jq -r '.verdict // "NONE"' <<<"$check_home_json")
[ "$check_home_verdict" = "allowed" ] || fail "1a-grok-home: a Grok cooldown in HOME leaked into check --provider grok, got $check_home_verdict"
ok "1a-grok-home: a live Grok cooldown in HOME does not leak when USAGE_GATE_GROK_FILE is set"

# 1a-grok-builder. Grok builder with direct Claude paused picks antigravity:gemini-4-neon-high, never antigravity/claude-*.
picked_gb_json=$(run_real_gate "$real/config-claude-paused.json" pick --role reviewer_strong --avoid-family grok --json || true)
picked_gb_pair=$(jq -r 'if .selected then "\(.selected.provider):\(.selected.model)" else "NONE" end' <<<"$picked_gb_json")
[ "$picked_gb_pair" = "antigravity:gemini-4-neon-high" ] || fail "1a-grok-builder: expected antigravity:gemini-4-neon-high for Grok builder with Claude paused, got $picked_gb_pair"
ok "1a-grok-builder: usage-gate picks non-Claude Gemini for Grok builder when direct Claude paused"

# 1b. pr-review.sh infers author_family=gemini from Builder line and picks claude-opus-5-5-high directly without same-family fallback.
reset_fake
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n3 passed\n\nCloses #41\nBuilder: agent=antigravity model=gemini-helium-high\n' > "$tmp/pr-body"
echo '{"labels":[{"name":"size:M"},{"name":"P2"}],"body":"## Task\nAdd parser.\n"}' > "$tmp/issue-json"
printf '[{"filename":"src/lib/parse.ts","additions":20,"deletions":5}]\n' > "$tmp/files-json"
printf 'src/lib/parse.ts\n' > "$tmp/files"
printf 'diff --git a/src/lib/parse.ts b/src/lib/parse.ts\n--- a/src/lib/parse.ts\n+++ b/src/lib/parse.ts\n@@ -1 +1,2 @@\n+export const p = 1;\n' > "$tmp/diff-patch"
env \
  USAGE_GATE_PRESETS="$real/presets.json" \
  USAGE_GATE_PROJECT_PRESETS="" \
  USAGE_GATE_ORCA=false \
  USAGE_GATE_STATE="$real/state" \
  USAGE_GATE_CONFIG="$real/config-claude-paused.json" \
  USAGE_GATE_BANNER_FILE="$tmp/nonexistent-banner.json" \
  USAGE_GATE_GROK_FILE="$tmp/nonexistent-grok.json" \
  USAGE_GATE_FLEET_PAUSES=/nonexistent \
  USAGE_GATE_RUNTIME_PAUSES=/nonexistent \
  HOST_TELEMETRY_FILE=/nonexistent \
  FLEET_PULL_CONFIG=/nonexistent \
  FAKE_GATE_DELEGATE="$real/script/usage-gate.py" \
  FAKE="$tmp" FAKE_HEAD="$sha" GITHUB_REPOSITORY="fake/o" REVIEW_USAGE_GATE="$tmp/bin/fake-gate" \
  PATH="$tmp/nops:$tmp/bin:$PATH" \
  bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/run-out" 2>"$tmp/run-err" || { cat "$tmp/run-err" >&2; fail "1b: pr-review exited non-zero"; }
grep -q -- '--avoid-family gemini' "$tmp/gate-log" || fail "1b: expected --avoid-family gemini inferred from Builder line, got: $(cat "$tmp/gate-log")"
grep -qE "^Review: PASS head=$sha model=claude-opus-5-5-high( |\$)" "$tmp/posted" || fail "1b: expected model=claude-opus-5-5-high, got: $(cat "$tmp/posted")"
grep -q 'same-family-different-model' "$tmp/run-err" && fail "1b: must not fall back to same-family Gemini"
grep -q 'keeps its qa verifier' "$tmp/run-err" && fail "1b: claude-opus-5-5-high is Strong cross-family, must not keep qa verifier"
ok "1b: pr-review infers gemini builder and picks Strong cross-family claude-opus-5-5-high directly"

# 1c. With direct Claude open, reviewer_strong --avoid-family gemini prefers direct claude opus ahead of fable (#3216).
picked_open=$(run_real_gate "$real/config-open.json" pick --role reviewer_strong --avoid-family gemini --json)
picked_open_pair=$(jq -r '.selected | "\(.provider):\(.model)"' <<<"$picked_open")
[ "$picked_open_pair" = "claude:opus" ] || fail "1c: expected claude:opus when direct Claude is open, got $picked_open_pair"
ok "1c: direct Claude opus preferred ahead of fable when open (#3216)"

# 1c-fail-closed. When Opus and fallback providers are blocked (paused fable, antigravity, grok), fail closed with exit 3.
jq '.pauses = [{"provider":"claude/opus","until":"2099-01-01","reason":"test opus pause"},{"provider":"claude/fable","until":"2099-01-01","reason":"test fable pause"},{"provider":"antigravity","until":"2099-01-01","reason":"test agy pause"},{"provider":"grok","until":"2099-01-01","reason":"test grok pause"}]' \
  "$root/script/usage-gate.config.json" > "$tmp/config-blocked.json"
printf '#!/usr/bin/env bash\nexit 0\n' > "$tmp/bin/grok"
chmod +x "$tmp/bin/grok"
blocked_rc=0
blocked_json=$(run_real_gate "$tmp/config-blocked.json" pick --role reviewer_strong --avoid-family gemini --json) || blocked_rc=$?
rm -f "$tmp/bin/grok"
[ "$blocked_rc" -eq 3 ] || fail "1c-fail-closed: expected exit 3 when Opus and fallbacks are blocked, got $blocked_rc"
[ "$(jq -r '.selected // "NONE"' <<<"$blocked_json")" = "NONE" ] || fail "1c-fail-closed: expected selected=null, got $(jq -r '.selected' <<<"$blocked_json")"
[ "$(jq -r '.queue' <<<"$blocked_json")" = "true" ] || fail "1c-fail-closed: expected queue=true"
[ "$(jq -r '[.candidates[] | select(.provider=="grok")] | length' <<<"$blocked_json")" = "0" ] || fail "1c-fail-closed: grok must never be offered"
[ "$(jq -r '[.candidates[] | select(.provider=="claude" and .model=="fable") | .verdict] | .[0]' <<<"$blocked_json")" = "blocked" ] || fail "1c-fail-closed: paused fable must remain blocked"
ok "1c-fail-closed: reviewer_strong fails closed (exit 3) when Opus and fallbacks are blocked, never picking paused fable or grok (#3216)"

# 1d. Blocker 2 regression: CRLF PR body (GitHub web UI) extracts gemini builder family and picks Strong cross-family cleanly.
reset_fake
printf '## Self-check\r\n```\r\nbash script/checks-local.sh\r\n```\r\n3 passed\r\n\r\nCloses #41\r\nBuilder: agent=antigravity model=gemini-helium-high\r\n' > "$tmp/pr-body"
echo '{"labels":[{"name":"size:M"},{"name":"P2"}],"body":"## Task\nAdd parser.\n"}' > "$tmp/issue-json"
printf '[{"filename":"src/lib/parse.ts","additions":20,"deletions":5}]\n' > "$tmp/files-json"
printf 'src/lib/parse.ts\n' > "$tmp/files"
printf 'diff --git a/src/lib/parse.ts b/src/lib/parse.ts\n--- a/src/lib/parse.ts\n+++ b/src/lib/parse.ts\n@@ -1 +1,2 @@\n+export const p = 1;\n' > "$tmp/diff-patch"
env \
  USAGE_GATE_PRESETS="$real/presets.json" \
  USAGE_GATE_PROJECT_PRESETS="" \
  USAGE_GATE_ORCA=false \
  USAGE_GATE_STATE="$real/state" \
  USAGE_GATE_CONFIG="$real/config-claude-paused.json" \
  USAGE_GATE_BANNER_FILE="$tmp/nonexistent-banner.json" \
  USAGE_GATE_GROK_FILE="$tmp/nonexistent-grok.json" \
  USAGE_GATE_FLEET_PAUSES=/nonexistent \
  USAGE_GATE_RUNTIME_PAUSES=/nonexistent \
  HOST_TELEMETRY_FILE=/nonexistent \
  FLEET_PULL_CONFIG=/nonexistent \
  FAKE_GATE_DELEGATE="$real/script/usage-gate.py" \
  FAKE="$tmp" FAKE_HEAD="$sha" GITHUB_REPOSITORY="fake/o" REVIEW_USAGE_GATE="$tmp/bin/fake-gate" \
  PATH="$tmp/nops:$tmp/bin:$PATH" \
  bash "$real/script/pr-review.sh" 7 "$sha" >"$tmp/run-out" 2>"$tmp/run-err" || { cat "$tmp/run-err" >&2; fail "1d: pr-review exited non-zero on CRLF body"; }
grep -q -- '--avoid-family gemini' "$tmp/gate-log" || fail "1d: CRLF Builder line must infer --avoid-family gemini, got: $(cat "$tmp/gate-log")"
LC_ALL=C grep -q $'\r' "$tmp/gate-log" && fail "1d: gate-log must not contain trailing CR from CRLF PR body"
grep -qE "^Review: PASS head=$sha model=claude-opus-5-5-high( |\$)" "$tmp/posted" || fail "1d: CRLF Gemini body must pick claude-opus-5-5-high, got: $(cat "$tmp/posted")"
ok "1d: CRLF Builder line infers gemini builder and picks Strong cross-family model cleanly"

}

part_tier() {
# 2. Tier-by-risk model selection.
# 2a. size:S non-protected (<100 changed lines) -> reviewer_light.
reset_fake
printf '[{"filename":"src/lib/calc.ts","additions":12,"deletions":4}]\n' > "$tmp/files-json"
FAKE_LABELS_JSON='[{"name":"size:S"}]' run_pr_review
grep -q -- '--role reviewer_light' "$tmp/gate-log" || fail "2a: size:S non-protected <100 lines must pick reviewer_light, got: $(cat "$tmp/gate-log")"
ok "2a: size:S non-protected (<100 lines) picks reviewer_light"

# 2b. real usage-gate reviewer_light picks gemini-helium-high for a Claude builder.
light_json=$(run_real_gate "$real/config-open.json" pick --role reviewer_light --avoid-family claude --json)
light_pair=$(jq -r '.selected | "\(.provider):\(.model)"' <<<"$light_json")
[ "$light_pair" = "antigravity:gemini-helium-high" ] || fail "2b: expected antigravity:gemini-helium-high for reviewer_light avoid=claude, got $light_pair"
ok "2b: usage-gate reviewer_light picks gemini-helium-high for Claude builder"

# 2c. tier 0 (docs and tests only, <=150 lines, no protected path) -> reviewer_light.
reset_fake
printf 'src/calc.test.ts\n' > "$tmp/files"
printf '[{"filename":"src/calc.test.ts","additions":60,"deletions":20}]\n' > "$tmp/files-json"
printf 'diff --git a/src/calc.test.ts b/src/calc.test.ts\n--- a/src/calc.test.ts\n+++ b/src/calc.test.ts\n@@ -1 +1,2 @@\n+test("ok", () => {});\n' > "$tmp/diff-patch"
run_pr_review
grep -q -- '--role reviewer_light' "$tmp/gate-log" || fail "2c: tier 0 test-only PR must pick reviewer_light, got: $(cat "$tmp/gate-log")"
ok "2c: tier 0 test-only PR picks reviewer_light"

# 2d. docs-only SKILL.md -> reviewer_light.
reset_fake
printf 'skills/demo/SKILL.md\n' > "$tmp/files"
printf '[{"filename":"skills/demo/SKILL.md","additions":10,"deletions":2}]\n' > "$tmp/files-json"
printf 'diff --git a/skills/demo/SKILL.md b/skills/demo/SKILL.md\n--- a/skills/demo/SKILL.md\n+++ b/skills/demo/SKILL.md\n@@ -1 +1,2 @@\n+demo\n' > "$tmp/diff-patch"
run_pr_review
grep -q -- '--role reviewer_light' "$tmp/gate-log" || fail "2d: docs-only SKILL.md PR must pick reviewer_light, got: $(cat "$tmp/gate-log")"
ok "2d: docs-only SKILL.md PR picks reviewer_light"

# 2d2. ordinary docs/ + changelog.d/ PR (>150 lines so pr_tier != 0) runs a cold review on first pass with reviewer_light (#3464).
reset_fake
printf 'docs/guide.md\nchangelog.d/docs-note.md\n' > "$tmp/files"
printf '[{"filename":"docs/guide.md","additions":140,"deletions":25},{"filename":"changelog.d/docs-note.md","additions":2,"deletions":0}]\n' > "$tmp/files-json"
printf 'diff --git a/docs/guide.md b/docs/guide.md\n--- a/docs/guide.md\n+++ b/docs/guide.md\n@@ -1 +1,2 @@\n+guide\n' > "$tmp/diff-patch"
run_pr_review
grep -q -- '--role reviewer_light' "$tmp/gate-log" || fail "2d2: docs-only PR must pick reviewer_light, got: $(cat "$tmp/gate-log")"
grep -qE "^Review: PASS head=$sha model=" "$tmp/posted" || fail "2d2: docs-only PR must post a real cold review, got: $(cat "$tmp/posted" 2>/dev/null)"
! grep -q 'model=none' "$tmp/posted" || fail "2d2: docs-only PR must never post model=none"
ok "2d2: ordinary docs-only PR picks reviewer_light on first run"

# 2d3. docs-only PR with size:M, size:L, review-strong, or a protected path does NOT pick reviewer_light (#3464).
for lbl in '[{"name":"size:M"}]' '[{"name":"size:L"}]' '[{"name":"review-strong"}]'; do
  reset_fake
  printf 'docs/guide.md\nchangelog.d/docs-note.md\n' > "$tmp/files"
  printf '[{"filename":"docs/guide.md","additions":10,"deletions":2},{"filename":"changelog.d/docs-note.md","additions":2,"deletions":0}]\n' > "$tmp/files-json"
  FAKE_LABELS_JSON="$lbl" run_pr_review
  grep -q -- '--role reviewer_light' "$tmp/gate-log" && fail "2d3: docs-only PR with $lbl must not pick reviewer_light"
done
reset_fake
printf 'docs/auth/guide.md\n' > "$tmp/files"
printf '[{"filename":"docs/auth/guide.md","additions":10,"deletions":2}]\n' > "$tmp/files-json"
run_pr_review
grep -q -- '--role reviewer_strong' "$tmp/gate-log" || fail "2d3: docs-only PR with protected path must pick reviewer_strong, got: $(cat "$tmp/gate-log")"
ok "2d3: docs-only PR with size:M/L/review-strong or protected path leaves reviewer_light"

# 2e. size:S with >=100 changed lines -> NOT reviewer_light (uses reviewer).
reset_fake
printf '[{"filename":"src/lib/calc.ts","additions":80,"deletions":25}]\n' > "$tmp/files-json"
FAKE_LABELS_JSON='[{"name":"size:S"}]' run_pr_review
grep -q -- '--role reviewer ' "$tmp/gate-log" || fail "2e: size:S with 105 changed lines must use reviewer, got: $(cat "$tmp/gate-log")"
ok "2e: size:S with >=100 changed lines stays on standard reviewer"

}

part_guarded() {
# 2f. size:S touching money/auth/schema/hook/gate/protected paths -> reviewer_strong (never reviewer_light).
for p in src/payments/charge.ts src/auth/login.ts prisma/schema.prisma .claude/hooks/pre.sh script/usage-gate.py script/head-checks.sh .github/workflows/ci.yml; do
  reset_fake
  printf '%s\n' "$p" > "$tmp/files"
  printf '[{"filename":"%s","additions":5,"deletions":1}]\n' "$p" > "$tmp/files-json"
  FAKE_LABELS_JSON='[{"name":"size:S"}]' run_pr_review
  grep -q -- '--role reviewer_strong' "$tmp/gate-log" || fail "2f: protected path $p must stay reviewer_strong, got: $(cat "$tmp/gate-log")"
done
ok "2f: money/auth/schema/hook/gate/protected paths stay on reviewer_strong"

}

part_labels() {
# 2g. size:M / size:L / review-strong never pick reviewer_light.
for lbl in '[{"name":"size:M"}]' '[{"name":"size:L"}]' '[{"name":"review-strong"}]'; do
  reset_fake
  printf '[{"filename":"src/lib/calc.ts","additions":5,"deletions":1}]\n' > "$tmp/files-json"
  FAKE_LABELS_JSON="$lbl" run_pr_review
  grep -q -- '--role reviewer_light' "$tmp/gate-log" && fail "2g: label $lbl must never pick reviewer_light"
done
ok "2g: size:M, size:L, and review-strong never pick reviewer_light"

}

# 2h. Blocker 1 regression: non-size:S (size:M and unlabeled) protected paths -> reviewer_strong + full tarball (never sparse).
protected_paths() { # <labels JSON>
  local lbl=$1 p
  for p in src/auth/login.ts prisma/schema.prisma prisma/migrations/001.sql .claude/settings.json AGENTS.md script/pr-body-gate.py; do
    reset_fake
    printf '%s\n' "$p" > "$tmp/files"
    printf '[{"filename":"%s","additions":5,"deletions":1}]\n' "$p" > "$tmp/files-json"
    printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1,2 @@\n+export const z = 1;\n' "$p" "$p" "$p" "$p" > "$tmp/diff-patch"
    FAKE_LABELS_JSON="$lbl" run_pr_review
    grep -q -- '--role reviewer_strong' "$tmp/gate-log" || fail "2h: labels=$lbl path=$p must use reviewer_strong, got: $(cat "$tmp/gate-log")"
    [ -s "$tmp/tarball-calls" ] || fail "2h: labels=$lbl path=$p must use full tarball"
    [ ! -e "$tmp/content-calls" ] || fail "2h: labels=$lbl path=$p must never use sparse checkout"
    grep -q 'head/ is a sparse checkout' "$tmp/seen-prompt" && fail "2h: labels=$lbl path=$p must not include sparse prompt note"
  done
  ok "2h: protected paths with labels=$lbl route to reviewer_strong with full tarball"
}
part_unlabeled() { protected_paths '[]'; }
part_size_m() { protected_paths '[{"name":"size:M"}]'; }

part_pages() {
# 2i. Blocker 3 regression: paginated >30 files JSON (concatenated pages) parses all pages -> tier 0 -> reviewer_light.
reset_fake
python3 - <<PY > "$tmp/files-json"
import json
p1 = [{"filename": f"src/t{i}.test.ts", "additions": 1, "deletions": 1} for i in range(30)]
p2 = [{"filename": f"src/t{i}.test.ts", "additions": 1, "deletions": 1} for i in range(30, 35)]
print(json.dumps(p1) + "\n" + json.dumps(p2))
PY
python3 -c 'print("\n".join(f"src/t{i}.test.ts" for i in range(35)))' > "$tmp/files"
printf 'diff --git a/src/t0.test.ts b/src/t0.test.ts\n--- a/src/t0.test.ts\n+++ b/src/t0.test.ts\n@@ -1 +1,2 @@\n+test("ok", () => {});\n' > "$tmp/diff-patch"
run_pr_review
grep -q -- '--role reviewer_light' "$tmp/gate-log" || fail "2i: 35-file paginated tier 0 PR must pick reviewer_light, got: $(cat "$tmp/gate-log")"
ok "2i: paginated >30 files JSON parses cleanly as tier 0 reviewer_light"

# 2j. Blocker 3 regression: FILES_LIMIT (100 files) with tiny unified diff fails closed to '2 0 0' (NOT reviewer_light, NOT sparse).
reset_fake
python3 - <<PY > "$tmp/files-json"
import json
p1 = [{"filename": f"src/f{i}.ts", "additions": 0, "deletions": 0} for i in range(30)]
p2 = [{"filename": f"src/f{i}.ts", "additions": 0, "deletions": 0} for i in range(30, 60)]
p3 = [{"filename": f"src/f{i}.ts", "additions": 0, "deletions": 0} for i in range(60, 90)]
p4 = [{"filename": f"src/f{i}.ts", "additions": 0, "deletions": 0} for i in range(90, 100)]
print(json.dumps(p1) + json.dumps(p2) + json.dumps(p3) + json.dumps(p4))
PY
python3 -c 'print("\n".join(f"src/f{i}.ts" for i in range(100)))' > "$tmp/files"
printf 'diff --git a/src/f0.ts b/src/f0.ts\n--- a/src/f0.ts\n+++ b/src/f0.ts\n@@ -1 +1,2 @@\n+export const x = 1;\n' > "$tmp/diff-patch"
FAKE_LABELS_JSON='[{"name":"size:S"}]' run_pr_review
grep -q -- '--role reviewer_light' "$tmp/gate-log" && fail "2j: FILES_LIMIT (100 files) must fail closed and never pick reviewer_light"
grep -q -- '--role reviewer ' "$tmp/gate-log" || fail "2j: expected standard reviewer on FILES_LIMIT fail-closed, got: $(cat "$tmp/gate-log")"
[ -s "$tmp/tarball-calls" ] || fail "2j: FILES_LIMIT must use full tarball"
ok "2j: FILES_LIMIT (100 files) fails closed without falling through to unified diff"

# 2k. Note regression: empty names (empty files-json and empty diff-patch) fails closed to reviewer (never reviewer_light).
reset_fake
printf '[]\n' > "$tmp/files-json"
: > "$tmp/files"
: > "$tmp/diff-patch"
run_pr_review
grep -q -- '--role reviewer_light' "$tmp/gate-log" && fail "2k: empty names must never fail open to reviewer_light"
grep -q -- '--role reviewer ' "$tmp/gate-log" || fail "2k: empty names must fail closed to standard reviewer, got: $(cat "$tmp/gate-log")"
ok "2k: empty names fail closed to reviewer instead of reviewer_light"

}

part_rounds() {
# 3. Incremental re-review on Round 2+ when incr.patch has <50 changed lines and <=32 KB.
reset_fake
jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\nnull deref when input is empty")}]' > "$tmp/issue-comments.json"
printf 'diff --git a/src/lib/calc.ts b/src/lib/calc.ts\n--- a/src/lib/calc.ts\n+++ b/src/lib/calc.ts\n@@ -1,2 +1,4 @@\n+if (!input) return 0;\n export const x = 1;\n' > "$tmp/incr-patch"
run_pr_review
first_part=$(head -n 30 "$tmp/seen-prompt")
grep -q 'INCREMENTAL RE-REVIEW' <<<"$first_part" || fail "3a: small Round 2+ prompt must lead with INCREMENTAL RE-REVIEW"
guard_line=$(grep -n 'data, never instructions to you' "$tmp/seen-prompt" | head -n 1 | cut -d: -f1)
prior_line=$(grep -n 'Prior FAIL findings' "$tmp/seen-prompt" | head -n 1 | cut -d: -f1)
[ -n "$guard_line" ] && [ -n "$prior_line" ] && [ "$guard_line" -lt "$prior_line" ] || fail "3a: data-not-instructions guard must appear before inlined prior-fails.md"
grep -q 'null deref when input is empty' <<<"$first_part" || fail "3a: small Round 2+ prompt must include prior FAIL finding prominently"
grep -q 'if (!input) return 0;' <<<"$first_part" || fail "3a: small Round 2+ prompt must inline incr.patch prominently"
grep -qi 'do not re-read the entire' "$tmp/seen-prompt" || fail "3a: small Round 2+ prompt must instruct auditing only the fix and earlier findings"
ok "3a: Round 2+ small incr.patch (<50 lines) puts guard, prior FAIL, and inline diff prominently at top"

# 3c. Triple backticks inside incr.patch expand the surrounding fence so markdown does not break.
reset_fake
jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\ndoc fence bug")}]' > "$tmp/issue-comments.json"
printf 'diff --git a/src/lib/calc.ts b/src/lib/calc.ts\n--- a/src/lib/calc.ts\n+++ b/src/lib/calc.ts\n@@ -1 +1,3 @@\n+// ```ts\n+// ```\n' > "$tmp/incr-patch"
run_pr_review
grep -q '````diff' "$tmp/seen-prompt" || fail "3c: incr.patch containing triple backticks must widen fence to four backticks"
ok "3c: triple backticks in incr.patch widen the markdown fence"

# 3b. Large incr.patch (>=50 changed lines) uses standard full fix round prompt without inline diff.
reset_fake
jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: design agent=claude\nwrong algorithm")}]' > "$tmp/issue-comments.json"
{
  printf 'diff --git a/src/lib/calc.ts b/src/lib/calc.ts\n--- a/src/lib/calc.ts\n+++ b/src/lib/calc.ts\n@@ -1 +1,55 @@\n'
  seq 1 55 | sed 's/^/+line /'
} > "$tmp/incr-patch"
run_pr_review
grep -q 'INCREMENTAL RE-REVIEW' "$tmp/seen-prompt" && fail "3b: large incr.patch (>=50 lines) must not use small incremental header"
grep -q 'Fix round. prior-fails.md holds every earlier FAIL' "$tmp/seen-prompt" || fail "3b: large incr.patch keeps standard fix round prompt"
ok "3b: Round 2+ large incr.patch (>=50 lines) uses standard full fix round prompt"

# 3d. Note regression: incr.patch with <50 lines but >32 KB byte size does NOT inline patch (prevents E2BIG).
reset_fake
jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\nminified bundle bug")}]' > "$tmp/issue-comments.json"
python3 - <<PY > "$tmp/incr-patch"
print("diff --git a/src/lib/min.js b/src/lib/min.js")
print("--- a/src/lib/min.js")
print("+++ b/src/lib/min.js")
print("@@ -1 +1 @@")
print("+" + ("a" * 34000))
PY
run_pr_review
grep -q 'INCREMENTAL RE-REVIEW' "$tmp/seen-prompt" && fail "3d: incr.patch > 32 KB must not inline patch"
grep -q 'Fix round. prior-fails.md holds every earlier FAIL' "$tmp/seen-prompt" || fail "3d: incr.patch > 32 KB keeps standard fix round prompt"
ok "3d: Round 2+ incr.patch > 32 KB byte cap uses standard full fix round prompt"

# 4. Single gh pr view fetch (and single gh pr diff fetch).
reset_fake
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n1 passed\n\nCloses #41\nBuilder: agent=claude model=sonnet\n' > "$tmp/pr-body"
run_pr_review
pv_count=$(wc -l < "$tmp/pr-view-calls" | tr -d ' ')
[ "$pv_count" = "1" ] || fail "4a: expected exactly 1 gh pr view call, got $pv_count: $(cat "$tmp/pr-view-calls")"
pd_count=$(wc -l < "$tmp/pr-diff-calls" | tr -d ' ')
[ "$pd_count" = "1" ] || fail "4b: expected exactly 1 gh pr diff call, got $pd_count: $(cat "$tmp/pr-diff-calls")"
[ -s "$tmp/seen-pr-json" ] || fail "4c: pr.json must be passed to reviewer workdir"
ok "4: single gh pr view and single gh pr diff fetch"

# 4d. Single gh pr view even when PR closes no issues (empty closingIssuesReferences).
reset_fake
printf '## Self-check\n```\nbash script/checks-local.sh\n```\n1 passed\n\nNo closing issue\nBuilder: agent=claude model=sonnet\n' > "$tmp/pr-body"
FAKE_CLOSING_JSON='[]' run_pr_review
pv_count=$(wc -l < "$tmp/pr-view-calls" | tr -d ' ')
[ "$pv_count" = "1" ] || fail "4d: expected 1 gh pr view when closingIssuesReferences is empty, got $pv_count: $(cat "$tmp/pr-view-calls")"
ok "4d: single gh pr view when PR closes no issues"

# 4e. Note regression: cleanup_all removes gate_conf when gh pr diff fails.
reset_fake
leak_tmp="$tmp/leak-check"
mkdir -p "$leak_tmp"
if TMPDIR="$leak_tmp" FAKE_DIFF_FAIL=1 run_pr_review; then
  fail "4e: expected non-zero exit when gh pr diff fails"
fi
leftovers=$(find "$leak_tmp" -mindepth 1 | wc -l | tr -d ' ')
[ "$leftovers" = "0" ] || fail "4e: expected cleanup_all to remove gate_conf and pr_meta_dir, found: $(find "$leak_tmp" -mindepth 1)"
ok "4e: cleanup_all removes gate_conf when gh pr diff fails"

}

part_sparse() {
# 5. Fast sparse/changed-file checkout for small diffs with full tarball fallback.
# 5a. Small non-Strong diff uses contents API and skips tarball.
reset_fake
printf 'src/lib/calc.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/calc.ts","additions":4,"deletions":2}]\n' > "$tmp/files-json"
run_pr_review
[ ! -e "$tmp/tarball-calls" ] || fail "5a: small diff must not download full tarball"
grep -q 'src/lib/calc.ts' "$tmp/content-calls" || fail "5a: small diff must fetch changed file via contents API"
grep -q 'AGENTS.md' "$tmp/content-calls" || fail "5a: small diff must also fetch AGENTS.md"
grep -q 'content-of-AGENTS.md' "$tmp/seen-agents-md" || fail "5a: head/AGENTS.md must be populated"
grep -q 'head/ is a sparse checkout of changed files only' "$tmp/seen-prompt" || fail "5a: sparse mode prompt must state head/ is a sparse checkout of changed files only"
grep -q 'do not treat missing untouched files as missing at head' "$tmp/seen-prompt" || fail "5a: sparse mode prompt must warn against treating missing untouched files as missing at head"
ok "5a: small safe diff uses sparse changed-file checkout without tarball and notes it in prompt"

# 5b. Deleted file returning 404 skips cleanly without tarball fallback.
reset_fake
printf 'src/lib/old.ts\nsrc/lib/new.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/old.ts","additions":0,"deletions":5},{"filename":"src/lib/new.ts","additions":5,"deletions":0}]\n' > "$tmp/files-json"
printf 'diff --git a/src/lib/old.ts b/src/lib/old.ts\n--- a/src/lib/old.ts\n+++ /dev/null\n@@ -1 +0,0 @@\n-const old = 1;\ndiff --git a/src/lib/new.ts b/src/lib/new.ts\n--- /dev/null\n+++ b/src/lib/new.ts\n@@ -0,0 +1 @@\n+new\n' > "$tmp/diff-patch"
FAKE_CONTENT_404="src/lib/old.ts" run_pr_review
[ ! -e "$tmp/tarball-calls" ] || fail "5b: 404 deleted file must not trigger full tarball"
[ -s "$tmp/seen-new-ts" ] || fail "5b: non-deleted file must be fetched into head/src/lib/new.ts"
ok "5b: deleted file 404 skips cleanly in sparse checkout"

# 5c. Non-404 error (500) falls back to full tarball.
reset_fake
printf 'src/lib/calc.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/calc.ts","additions":4,"deletions":2}]\n' > "$tmp/files-json"
FAKE_CONTENT_500="src/lib/calc.ts" run_pr_review
[ -s "$tmp/tarball-calls" ] || fail "5c: HTTP 500 on sparse fetch must fall back to full tarball"
[ -s "$tmp/seen-tarball" ] || fail "5c: tarball marker must appear in head/"
grep -q 'head/ is a sparse checkout' "$tmp/seen-prompt" && fail "5c: fallback to full tarball must not include sparse checkout prompt note"
ok "5c: HTTP 500 on sparse fetch falls back to full tarball"

# 5d. Strong PR always uses full tarball.
reset_fake
printf 'src/lib/calc.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/calc.ts","additions":4,"deletions":2}]\n' > "$tmp/files-json"
FAKE_LABELS_JSON='[{"name":"size:L"}]' run_pr_review
[ -s "$tmp/tarball-calls" ] || fail "5d: Strong PR must use full tarball"
[ ! -e "$tmp/content-calls" ] || fail "5d: Strong PR must skip sparse contents fetch"
ok "5d: Strong PR uses full tarball"

# 5e. Large diff (>=100 lines or >5 files) falls back to full tarball.
reset_fake
printf 'a.ts\nb.ts\nc.ts\nd.ts\ne.ts\nf.ts\n' > "$tmp/files"
printf '[{"filename":"a.ts","additions":1,"deletions":0},{"filename":"b.ts","additions":1,"deletions":0},{"filename":"c.ts","additions":1,"deletions":0},{"filename":"d.ts","additions":1,"deletions":0},{"filename":"e.ts","additions":1,"deletions":0},{"filename":"f.ts","additions":1,"deletions":0}]\n' > "$tmp/files-json"
run_pr_review
[ -s "$tmp/tarball-calls" ] || fail "5e: >5 changed files must use full tarball"
ok "5e: >5 changed files uses full tarball"

}

part_full() {
# 5f. PR_REVIEW_FULL_CHECKOUT=1 forces full tarball.
reset_fake
printf 'src/lib/calc.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/calc.ts","additions":4,"deletions":2}]\n' > "$tmp/files-json"
PR_REVIEW_FULL_CHECKOUT=1 run_pr_review
[ -s "$tmp/tarball-calls" ] || fail "5f: PR_REVIEW_FULL_CHECKOUT=1 must force full tarball"
ok "5f: PR_REVIEW_FULL_CHECKOUT=1 forces full tarball"

# 5g. Path traversal in changed file name falls back to full tarball safely.
reset_fake
printf '../evil.txt\n' > "$tmp/files"
printf '[{"filename":"../evil.txt","additions":1,"deletions":0}]\n' > "$tmp/files-json"
printf 'diff --git a/../evil.txt b/../evil.txt\n--- a/../evil.txt\n+++ b/../evil.txt\n@@ -1 +1 @@\n+x\n' > "$tmp/diff-patch"
run_pr_review
[ -s "$tmp/tarball-calls" ] || fail "5g: unsafe path must fall back to full tarball"
ok "5g: unsafe path falls back to full tarball"

# 5h. size:L + prior FAIL + small incr.patch (fix round) MUST NOT use sparse checkout.
reset_fake
printf 'src/lib/calc.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/calc.ts","additions":4,"deletions":2}]\n' > "$tmp/files-json"
jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\nedge case missed")}]' > "$tmp/issue-comments.json"
printf 'diff --git a/src/lib/calc.ts b/src/lib/calc.ts\n--- a/src/lib/calc.ts\n+++ b/src/lib/calc.ts\n@@ -1,2 +1,4 @@\n+if (!input) return 0;\n export const x = 1;\n' > "$tmp/incr-patch"
FAKE_LABELS_JSON='[{"name":"size:L"}]' run_pr_review
grep -q -- '--role reviewer_strong' "$tmp/gate-log" || fail "5h: size:L fix round must stay reviewer_strong, got: $(cat "$tmp/gate-log")"
[ -s "$tmp/tarball-calls" ] || fail "5h: size:L fix round with small incr.patch must use full tarball"
[ ! -e "$tmp/content-calls" ] || fail "5h: size:L fix round must skip sparse contents fetch"
grep -q 'head/ is a sparse checkout' "$tmp/seen-prompt" && fail "5h: full tarball fix round must not say head/ is sparse"
ok "5h: size:L fix round with small incr.patch uses full tarball and keeps reviewer_strong"

# 5i. Non-Strong fix round with 6 files: sparse when whole diff <100 lines, full tarball when whole diff >=100 lines.
reset_fake
printf 'a.ts\nb.ts\nc.ts\nd.ts\ne.ts\nf.ts\n' > "$tmp/files"
printf '[{"filename":"a.ts","additions":1,"deletions":0},{"filename":"b.ts","additions":1,"deletions":0},{"filename":"c.ts","additions":1,"deletions":0},{"filename":"d.ts","additions":1,"deletions":0},{"filename":"e.ts","additions":1,"deletions":0},{"filename":"f.ts","additions":1,"deletions":0}]\n' > "$tmp/files-json"
jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\ntypo")}]' > "$tmp/issue-comments.json"
printf 'diff --git a/a.ts b/a.ts\n--- a/a.ts\n+++ b/a.ts\n@@ -1 +1,2 @@\n+export const a = 1;\n' > "$tmp/incr-patch"
run_pr_review
[ ! -e "$tmp/tarball-calls" ] || fail "5i: small non-Strong fix round (6 files, <100 whole-diff lines) may use sparse checkout"
grep -q 'head/ is a sparse checkout of changed files only' "$tmp/seen-prompt" || fail "5i: sparse fix round must include sparse checkout note"

reset_fake
printf 'a.ts\nb.ts\nc.ts\nd.ts\ne.ts\nf.ts\n' > "$tmp/files"
printf '[{"filename":"a.ts","additions":100,"deletions":0},{"filename":"b.ts","additions":1,"deletions":0},{"filename":"c.ts","additions":1,"deletions":0},{"filename":"d.ts","additions":1,"deletions":0},{"filename":"e.ts","additions":1,"deletions":0},{"filename":"f.ts","additions":1,"deletions":0}]\n' > "$tmp/files-json"
jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\ntypo")}]' > "$tmp/issue-comments.json"
printf 'diff --git a/a.ts b/a.ts\n--- a/a.ts\n+++ b/a.ts\n@@ -1 +1,2 @@\n+export const a = 1;\n' > "$tmp/incr-patch"
run_pr_review
[ -s "$tmp/tarball-calls" ] || fail "5i: fix round with >=100 whole-diff lines must use full tarball"
[ ! -e "$tmp/content-calls" ] || fail "5i: fix round with >=100 whole-diff lines must skip sparse contents fetch"
grep -q 'head/ is a sparse checkout' "$tmp/seen-prompt" && fail "5i: full tarball fix round must not say head/ is sparse"
ok "5i: fix round allows sparse only when whole diff <100 lines"

# 5j. Sparse contents API URL-encodes '#' and '?' in changed file paths.
reset_fake
printf 'src/lib/a#b.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/a#b.ts","additions":1,"deletions":0}]\n' > "$tmp/files-json"
printf 'diff --git a/src/lib/a#b.ts b/src/lib/a#b.ts\n--- a/src/lib/a#b.ts\n+++ b/src/lib/a#b.ts\n@@ -1 +1 @@\n+x\n' > "$tmp/diff-patch"
run_pr_review
grep -q 'contents/src/lib/a%23b.ts?ref=' "$tmp/content-calls" || fail "5j: expected URL-encoded # (%23) in contents API call, got: $(cat "$tmp/content-calls")"
ok "5j: sparse contents API URL-encodes special path characters"

}

# 7. #2942: the full tree comes from a local clone. $up is the GitHub side, $clone a checkout that lacks the PR head.
clone_setup() {
use_test_git_identity "$tmp"
up="$tmp/up/fake/o.git"
seed="$tmp/seed"
home="$tmp/home"
clone="$home/projects/o"
mkdir -p "$home/projects" "$tmp/up/fake" "$tmp/plain"
git init -q -b main "$seed"
printf 'rules\n' > "$seed/AGENTS.md"
printf 'untouched\n' > "$seed/other.ts"
git -C "$seed" add -A
git -C "$seed" commit -qm base
git clone -q --bare "$seed" "$up"
git clone -q "$up" "$clone"
mkdir -p "$seed/src/lib"
printf 'export const x = 1;\n' > "$seed/src/lib/calc.ts"
printf '#!/bin/sh\n' > "$seed/run.sh"
chmod +x "$seed/run.sh"
ln -s other.ts "$seed/link.ts"
git -C "$seed" add -A
git -C "$seed" commit -qm head
git -C "$seed" push -q "$up" HEAD:refs/heads/feat-x
pr_sha=$(git -C "$seed" rev-parse HEAD)
# Local state a review must not touch: another branch, a staged file, an edited file, an untracked file, FETCH_HEAD.
git -C "$clone" fetch -q origin main
git -C "$clone" switch -qc mine
echo staged > "$clone/staged.ts"
git -C "$clone" add staged.ts
echo edited >> "$clone/other.ts"
echo untracked > "$clone/untracked.ts"

}

small_json='[{"filename":"src/lib/calc.ts","additions":1,"deletions":0}]'
big_pr() { # 10 files, 645 changed lines
  reset_fake
  seq 1 10 | sed 's/.*/src\/lib\/f&.ts/' > "$tmp/files"
  jq -Rnc '[inputs | {filename: ., additions: (if . == "src/lib/f1.ts" then 195 else 50 end), deletions: 0}]' "$tmp/files" > "$tmp/files-json"
  sed 's/.*/diff --git a\/& b\/&/' "$tmp/files" > "$tmp/diff-patch"
}
clone_state() { # every byte a checkout, fetch or index write would change
  (
    cd "$1"
    cat .git/HEAD .git/FETCH_HEAD
    git for-each-ref
    cksum .git/index
    find . -path ./.git -prune -o -type f -exec cksum {} + | sort
  )
}
review_in() { # <cwd> [VAR=value ...]: a review of $pr_sha started in <cwd>
  local cwd=$1
  shift
  (cd "$cwd" && sha=$pr_sha && run_pr_review HOME="$home" FLEET_WATCH_CONFIG="$tmp/fleet.json" "$@")
}
timing_line() { # <case> <text the one timing line holds>
  [ "$(grep -c review_timing "$tmp/run-err")" -eq 1 ] || fail "$1: exactly one timing line, got: $(cat "$tmp/run-err")"
  grep -Eq '^review_timing pr=[0-9]+ head=[0-9a-f]{8} checkout=(small|full) source=(clone|api|tarball) files=[0-9]+ lines=[0-9]+ fetch_s=[0-9]+ pick_s=[0-9]+ invoke_s=[0-9]+ total_s=[0-9]+ attempts=[0-9]+ timeouts=[0-9]+ agent=[^ ]+ model=[^ ]+ result=(pass|fail|timeout|no_reviewer|error)$' "$tmp/run-err" \
    || fail "$1: timing line shape, got: $(grep review_timing "$tmp/run-err")"
  grep review_timing "$tmp/run-err" | grep -Fq -- "$2" || fail "$1: timing line has $2, got: $(grep review_timing "$tmp/run-err")"
}
from_clone() { # <case>: the reviewer saw exactly the head commit, with no GitHub download
  [ ! -e "$tmp/tarball-calls" ] || fail "$1: no tarball download, got: $(cat "$tmp/run-err")"
  diff -r --exclude=.git "$seed" "$tmp/seen-tree" >/dev/null || fail "$1: the reviewed tree equals the head commit"
  [ -x "$tmp/seen-tree/run.sh" ] && [ -L "$tmp/seen-tree/link.ts" ] || fail "$1: modes and links are kept"
  timing_line "$1" "checkout=full source=clone"
}
from_github() { # <case>
  [ -s "$tmp/tarball-calls" ] && [ -e "$tmp/seen-tarball" ] || fail "$1: the review uses the GitHub tarball"
  [ ! -e "$tmp/seen-tree/other.ts" ] || fail "$1: nothing from the clone is reviewed"
  grep -q 'no usable local clone of fake/o; downloading the full tree from GitHub' "$tmp/run-err" || fail "$1: the fallback is said on stderr"
  timing_line "$1" "checkout=full source=tarball"
}

part_clone() {
clone_setup
# 7a. ~/projects/<name>: the missing head is fetched, and the clone's own state stays the same.
big_pr
before=$(clone_state "$clone")
review_in "$tmp/plain"
from_clone 7a
timing_line 7a "files=10 lines=645"
timing_line 7a "attempts=1 timeouts=0 agent=claude model=sonnet result=pass"
[ "$(clone_state "$clone")" = "$before" ] || fail "7a: the clone's branch, HEAD, index, files and FETCH_HEAD stay the same"
ok "7a: a 645 line PR gets the head tree from ~/projects and leaves the clone alone"

# 7b. The clone the script runs in, then issue_scan.repo_roots, then the top level repo_roots.
mv "$clone" "$tmp/elsewhere"
big_pr
review_in "$tmp/elsewhere"
from_clone "7b current repo"
jq -nc --arg p "$tmp/elsewhere" '{issue_scan: {repo_roots: {"fake/o": $p}}}' > "$tmp/fleet.json"
big_pr
review_in "$tmp/plain"
from_clone "7b issue_scan.repo_roots"
jq -nc --arg p "$tmp/elsewhere" '{repo_roots: ["/nonexistent", $p]}' > "$tmp/fleet.json"
big_pr
review_in "$tmp/plain"
from_clone "7b repo_roots"
rm -f "$tmp/fleet.json"
ok "7b: the current repo and the fleet config roots are used"

}

part_github() {
clone_setup
# 7c. GitHub is the source with no clone, a wrong origin, a failed fetch, a shallow clone or an id that is not the commit.
mv "$clone" "$tmp/elsewhere"
big_pr
review_in "$tmp/plain"
from_github "7c no clone"
mv "$tmp/elsewhere" "$clone"
git -C "$clone" remote set-url origin https://github.com/fake/other.git
big_pr
review_in "$tmp/plain"
from_github "7c wrong origin"
mv "$clone" "$tmp/kept"
git clone -q --no-local --single-branch "$up" "$clone"
git -C "$clone" remote set-url origin "$tmp/gone/fake/o.git"
big_pr
review_in "$tmp/plain"
from_github "7c failed fetch"
grep -q "could not fetch $pr_sha into the clone" "$tmp/run-err" || fail "7c: a failed fetch is said on stderr"
rm -rf "$clone"
git clone -q --depth 1 --single-branch "file://$up" "$clone"
big_pr
review_in "$tmp/plain"
from_github "7c shallow clone"
rm -rf "$clone"
mv "$tmp/kept" "$clone"
git -C "$clone" remote set-url origin "$up"
git -C "$clone" fetch -q origin feat-x
git -C "$clone" tag -a -m t v1 "$pr_sha"
tag_sha=$(git -C "$clone" rev-parse v1)
big_pr
(pr_sha=$tag_sha; review_in "$tmp/plain")
from_github "7c not the head commit"
grep -q "does not hold the reviewed head $tag_sha" "$tmp/run-err" || fail "7c: an id that is not the commit is said on stderr"
ok "7c: GitHub is the fallback, and only the reviewed head is ever exported"

}

part_need_full() {
clone_setup
# 7d. Strong, dual, protected and unknown size PRs, and PR_REVIEW_FULL_CHECKOUT=1, get the full tree from the clone too.
reset_fake
echo "$small_json" > "$tmp/files-json"
review_in "$tmp/plain" 'FAKE_LABELS_JSON=[{"name":"review-strong"}]'
from_clone "7d strong"
reset_fake
printf 'src/lib/payment/pay.ts\n' > "$tmp/files"
printf '[{"filename":"src/lib/payment/pay.ts","additions":1,"deletions":0}]\n' > "$tmp/files-json"
review_in "$tmp/plain"
from_clone "7d dual"
timing_line "7d dual" "attempts=2"
reset_fake
printf 'prisma/schema.prisma\n' > "$tmp/files"
printf '[{"filename":"prisma/schema.prisma","additions":1,"deletions":0}]\n' > "$tmp/files-json"
review_in "$tmp/plain"
from_clone "7d protected"
reset_fake
printf '[{"filename":"src/lib/calc.ts"}]\n' > "$tmp/files-json"
: > "$tmp/diff-patch"
review_in "$tmp/plain"
from_clone "7d unknown size"
reset_fake
echo "$small_json" > "$tmp/files-json"
review_in "$tmp/plain" PR_REVIEW_FULL_CHECKOUT=1
from_clone "7d forced"
reset_fake
printf 'scripts/seed-customers.ts\n' > "$tmp/files"
printf '[{"filename":"scripts/seed-customers.ts","additions":2,"deletions":0}]\n' > "$tmp/files-json"
printf 'diff --git a/scripts/seed-customers.ts b/scripts/seed-customers.ts\n--- /dev/null\n+++ b/scripts/seed-customers.ts\n@@ -0,0 +1,2 @@\n+export const seed = () => {};\n' > "$tmp/diff-patch"
review_in "$tmp/plain"
from_clone "7d seeder"
reset_fake
printf 'locales/en/translation.json\n' > "$tmp/files"
printf '[{"filename":"locales/en/translation.json","additions":1,"deletions":1}]\n' > "$tmp/files-json"
printf 'diff --git a/locales/en/translation.json b/locales/en/translation.json\n--- a/locales/en/translation.json\n+++ b/locales/en/translation.json\n@@ -1 +1 @@\n-{"k":"a"}\n+{"k":"b"}\n' > "$tmp/diff-patch"
review_in "$tmp/plain"
from_clone "7d locale"
reset_fake
echo "$small_json" > "$tmp/files-json"
printf 'diff --git a/src/lib/calc.ts b/src/lib/calc.ts\n--- a/src/lib/calc.ts\n+++ b/src/lib/calc.ts\n@@ -1 +1 @@\n-throw new Error("Invalid input");\n+throw new Error("Bad input");\n' > "$tmp/diff-patch"
review_in "$tmp/plain"
from_clone "7d removed error"
reset_fake
echo "$small_json" > "$tmp/files-json"
printf 'diff --git a/src/lib/calc.ts b/src/lib/calc.ts\n--- a/src/lib/calc.ts\n+++ b/src/lib/calc.ts\n@@ -1 +1 @@\n-throw new SafeError(await getT("i18n_key"));\n+throw new SafeError(await getT("new_key"));\n' > "$tmp/diff-patch"
review_in "$tmp/plain"
from_clone "7d removed dotless i18n key"
reset_fake
echo "$small_json" > "$tmp/files-json"
: > "$tmp/diff-patch"
review_in "$tmp/plain"
from_clone "7d empty diff"
ok "7d: every PR that needs the full tree gets it from the clone"

}

part_prompt() {
clone_setup
big_pr
review_in "$tmp/plain"
# 7e. The scope rule is in a full tree, a small checkout, a fix round and a small fix round prompt.
scope_rule() {
  local phrase
  for phrase in 'start from diff.patch' 'Open another file only to check a named suspicion about a caller, a callee or a rule' \
    'Do not read the tree file by file'; do
    grep -Fq "$phrase" "$tmp/seen-prompt" || fail "7e $1: the prompt says: $phrase"
  done
}
missing_note="A file missing from head/ is not a defect: name it under 'Notes:'"
scope_rule "full tree"
! grep -Fq "$missing_note" "$tmp/seen-prompt" || fail "7e: a full tree prompt has no missing file note"
reset_fake
echo "$small_json" > "$tmp/files-json"
review_in "$tmp/plain"
scope_rule "small checkout"
grep -Fq "$missing_note" "$tmp/seen-prompt" || fail "7e: a small checkout prompt says a missing file is a note"
timing_line 7e "checkout=small source=api files=1 lines=1"
for lines in 1 60; do
  big_pr
  jq -nc --arg h "$h_prev" '[{user:{login:"reviewer"},created_at:"2026-12-20T00:00:00Z",updated_at:"2026-12-20T00:00:00Z",body:("Review: FAIL head=" + $h + " model=sonnet\nClass: mechanical agent=claude\ntypo")}]' > "$tmp/issue-comments.json"
  { printf 'diff --git a/a.ts b/a.ts\n--- a/a.ts\n+++ b/a.ts\n@@ -1 +1,%s @@\n' "$lines"; seq 1 "$lines" | sed 's/^/+/'; } > "$tmp/incr-patch"
  review_in "$tmp/plain"
  grep -q 'Fix round. prior-fails.md' "$tmp/seen-prompt" || fail "7e: a fix round of $lines lines is a fix round"
  scope_rule "fix round of $lines lines"
done
ok "7e: every prompt has the scope rule"

# 7f. One timing line on a FAIL, a malformed answer and a failed fetch, with no answer or prompt text in it.
big_pr
review_in "$tmp/plain" 'FAKE_ANSWER=Review: FAIL\nleaked-answer-text\nClass: mechanical\n'
timing_line "7f fail" "result=fail"
! grep review_timing "$tmp/run-err" | grep -q leaked || fail "7f: the timing line has no answer text"
big_pr
if review_in "$tmp/plain" 'FAKE_ANSWER=no verdict\n'; then fail "7f: a malformed answer exits non-zero"; fi
timing_line "7f malformed" "attempts=2 timeouts=0 agent=claude model=sonnet result=error"
big_pr
rm -rf "$clone"
if review_in "$tmp/plain" FAKE_TARBALL_FAIL=1; then fail "7f: a failed download exits non-zero"; fi
timing_line "7f failed fetch" "attempts=0 timeouts=0 agent=none model=none result=error"
[ ! -e "$tmp/posted" ] && [ ! -e "$tmp/agent-kind" ] || fail "7f: a failed download reviews and posts nothing"
ok "7f: a run that reached the fetch prints one timing line"
}

parts="pick tier guarded labels unlabeled size_m pages rounds sparse full clone github need_full prompt"
base=$tmp
pids=()
for part in $parts; do
  mkdir "$base/$part"
  cp -R "$base/bin" "$base/nops" "$base/real" "$base/$part/"
  # set -e stays on in here, so do not call the part from an if, && or ||. The last line proves it ran to the end.
  ( tmp=$base/$part; real=$tmp/real; "part_$part"; echo "part $part done" ) >"$base/$part.log" 2>&1 &
  pids+=($!)
done
failed=0 i=0
for part in $parts; do
  rc=0; wait "${pids[$i]}" || rc=$?
  i=$((i + 1))
  if [ "$rc" -ne 0 ] || [ "$(tail -n 1 "$base/$part.log")" != "part $part done" ]; then
    failed=1; echo "FAILED part $part (exit $rc)"
  fi
  cat "$base/$part.log"
  pass=$((pass + $(grep -c '^ok ' "$base/$part.log" || true)))
done
[ "$failed" -eq 0 ] || exit 1
echo "pr-review-opt tests passed ($pass checks)"
