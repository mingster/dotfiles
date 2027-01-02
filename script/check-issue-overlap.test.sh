#!/usr/bin/env bash
# Tests for script/check-issue-overlap.sh (#1678). A fake gh answers from files in $FAKE.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/lib/asdf-pin.sh
. "$ROOT/script/tests/lib/asdf-pin.sh"
SCRIPT="$ROOT/script/check-issue-overlap.sh"
TMP="$(cd -P "$(mktemp -d)" && pwd)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" FAKE="$TMP/fake"; mkdir -p "$HOME" "$TMP/bin" "$FAKE"
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

cat >"$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "issue view") cat "$FAKE/issue-$3.md" ;;
  "issue list") cat "$FAKE/inflight.json" ;;
  "pr list") cat "$FAKE/prs.json" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

cat >"$FAKE/issue-10.md" <<'B'
Do the thing.

## Allowed files
- script/alpha.sh
- `script/tests/alpha.test.sh`

## Verify
bash script/checks-local.sh
B
echo '[]' >"$FAKE/inflight.json"
echo '[]' >"$FAKE/prs.json"
run() { out=$(bash "$SCRIPT" "$@" 2>&1); rc=$?; }

run 10
[ "$rc" -eq 0 ] && ok "no in-flight work: no overlap" || bad "clean (rc=$rc, $out)"

jq -n '[{number: 11, body: "x\n\n## Allowed files\n- script/other.sh\n- script/alpha.sh\n"}]' >"$FAKE/inflight.json"
run 10
if [ "$rc" -eq 1 ] && grep -qF "script/alpha.sh" <<<"$out" && grep -qF "#11" <<<"$out"; then ok "an in-progress issue on the same file overlaps and is named"; else bad "issue overlap (rc=$rc, $out)"; fi

jq -n '[{number: 10, body: "## Allowed files\n- script/alpha.sh\n"}]' >"$FAKE/inflight.json"
run 10
[ "$rc" -eq 0 ] && ok "the issue itself is not an overlap" || bad "self (rc=$rc, $out)"

echo '[]' >"$FAKE/inflight.json"
jq -n '[{number: 20, body: "Closes #99", files: [{path: "script/tests/alpha.test.sh"}]}]' >"$FAKE/prs.json"
run 10
if [ "$rc" -eq 1 ] && grep -qF "script/tests/alpha.test.sh" <<<"$out" && grep -qF "PR #20" <<<"$out"; then ok "an open PR touching an allowed file overlaps and is named"; else bad "PR overlap (rc=$rc, $out)"; fi

jq -n '[{number: 20, body: "Closes #10", files: [{path: "script/alpha.sh"}]}]' >"$FAKE/prs.json"
run 10
[ "$rc" -eq 0 ] && ok "the issue's own PR is not an overlap" || bad "own PR (rc=$rc, $out)"

jq -n '[{number: 21, body: "x", files: [{path: "docs/readme.md"}]}]' >"$FAKE/prs.json"
jq -n '[{number: 12, body: "## Allowed files\n- script/tests/\n"}]' >"$FAKE/inflight.json"
run 10
if [ "$rc" -eq 1 ] && grep -qF "#12" <<<"$out"; then ok "a directory entry covers the files under it"; else bad "dir overlap (rc=$rc, $out)"; fi

echo '[]' >"$FAKE/inflight.json"; echo '[]' >"$FAKE/prs.json"
printf 'Fix.\n\n## Allowed files\n- script/beta.sh\n' >"$TMP/brief.md"
jq -n '[{number: 13, body: "Allowed files: script/beta.sh"}]' >"$FAKE/inflight.json"
run --spec "$TMP/brief.md" 10
if [ "$rc" -eq 1 ] && grep -qF "script/beta.sh" <<<"$out"; then ok "--spec reads the Allowed files of the brief and the inline form of others"; else bad "--spec (rc=$rc, $out)"; fi

printf 'No allowed files here.\n' >"$FAKE/issue-14.md"
run 14
[ "$rc" -eq 0 ] && ok "an issue with no Allowed files cannot overlap" || bad "no allowed (rc=$rc, $out)"

# multi-line "Allowed files:" list, and a bold section after it is not a path list
echo '[]' >"$FAKE/prs.json"
jq -n '[{number: 15, body: "Allowed files:\n- script/gamma.sh\n\n**Out of scope:** do not edit script/zeta.sh\n"}]' >"$FAKE/inflight.json"
printf 'x\n\n## Allowed files\n- script/gamma.sh\n' >"$FAKE/issue-16.md"
run 16
[ "$rc" -eq 1 ] && grep -qF "#15" <<<"$out" && ok "a multi-line Allowed files: list is read" || bad "multi-line (rc=$rc, $out)"
printf 'x\n\n## Allowed files\n- script/q.sh\n\n**Out of scope:** do not edit script/zeta.sh\n' >"$FAKE/issue-17.md"
run 17
[ "$rc" -eq 0 ] && ok "text under a bold section after Allowed files is not a path" || bad "bold section (rc=$rc, $out)"

# the brief without Allowed files still checks the issue body
printf 'Fix.\n\n## Out of scope\nnothing\n' >"$TMP/brief2.md"
run --spec "$TMP/brief2.md" 16
[ "$rc" -eq 1 ] && ok "--spec without Allowed files falls back to the issue body" || bad "spec fallback (rc=$rc, $out)"

# owner-reviewed files mixed with code: a warning, not a refusal
echo '[]' >"$FAKE/inflight.json"; echo '[]' >"$FAKE/prs.json"
printf 'x\n\n## Allowed files\n- script/mix.sh\n- .claude/hooks/guard-bash.py\n' >"$FAKE/issue-30.md"
run 30
if [ "$rc" -eq 0 ] && grep -qF "mix owner-reviewed" <<<"$out" && grep -qF "two issues" <<<"$out"; then ok "a hook mixed with code warns and still exits 0"; else bad "mixed warn (rc=$rc, $out)"; fi
printf 'x\n\n## Allowed files\n- script/only.sh\n- script/tests/only.test.sh\n' >"$FAKE/issue-31.md"
run 31
if [ "$rc" -eq 0 ] && ! grep -qF "warning" <<<"$out"; then ok "code only: no warning"; else bad "code only (rc=$rc, $out)"; fi
printf 'x\n\n## Allowed files\n- templates/agent-team/docs/agents/team.md\n- changelog.d/1-x.md\n- docs/agents/team-reference.md\n' >"$FAKE/issue-32.md"
run 32
if [ "$rc" -eq 0 ] && ! grep -qF "warning" <<<"$out"; then ok "owner-reviewed docs only: no warning"; else bad "docs only (rc=$rc, $out)"; fi

printf 'x\n\n## Allowed files\n- script/foo.sh\n- templates/agent-team/docs/agents/elon-dispatch.md\n' >"$FAKE/issue-33.md"
run 33
if [ "$rc" -eq 0 ] && ! grep -qF "warning" <<<"$out"; then ok "a template docs/agents file mixed with code does not warn"; else bad "template docs (rc=$rc, $out)"; fi
printf 'x\n\n## Allowed files\n- script/foo.sh\n- .claude/agents/fullstack-dev.md\n- .claude/model-routing.md\n- docs/agents/team-facts.md\n' >"$FAKE/issue-35.md"
run 35
if [ "$rc" -eq 0 ] && ! grep -qF "warning" <<<"$out"; then ok "role file, model-routing.md and docs/agents mixed with code do not warn"; else bad "role file (rc=$rc, $out)"; fi
printf 'x\n\n## Allowed files\n- script/foo.sh\n- docs/intent/x/intent.md\n' >"$FAKE/issue-36.md"
run 36
if [ "$rc" -eq 0 ] && grep -qF "mix owner-reviewed" <<<"$out"; then ok "an intent file mixed with code warns"; else bad "intent (rc=$rc, $out)"; fi
printf 'x\n\n## Allowed files\n- AGENTS.md\n- docs/agents/\n' >"$FAKE/issue-34.md"
run 34
if [ "$rc" -eq 0 ] && ! grep -qF "warning" <<<"$out"; then ok "a directory entry is not code"; else bad "dir entry (rc=$rc, $out)"; fi

# shared append-only paths from the config key overlap_shared_paths (#2050)
export FLEET_WATCH_CONFIG="$TMP/fleet-watch.json"
echo '{"overlap_shared_paths": ["**/translation.json"]}' >"$FLEET_WATCH_CONFIG"
echo '[]' >"$FAKE/inflight.json"; echo '[]' >"$FAKE/prs.json"
printf 'x\n\n## Allowed files\n- i18n/en/translation.json\n' >"$FAKE/issue-40.md"
jq -n '[{number: 41, body: "## Allowed files\n- i18n/en/translation.json\n"}]' >"$FAKE/inflight.json"
run 40
if [ "$rc" -eq 0 ] && grep -qF "ignored shared path: i18n/en/translation.json" <<<"$out"; then ok "a shared-path-only overlap with an in-progress issue is allowed and named"; else bad "shared in-flight (rc=$rc, $out)"; fi

echo '[]' >"$FAKE/inflight.json"
jq -n '[{number: 42, body: "x", files: [{path: "i18n/en/translation.json"}]}]' >"$FAKE/prs.json"
run 40
if [ "$rc" -eq 0 ] && grep -qF "ignored shared path: i18n/en/translation.json" <<<"$out"; then ok "a shared-path-only overlap with an open PR is allowed and named"; else bad "shared PR (rc=$rc, $out)"; fi

printf 'x\n\n## Allowed files\n- i18n/en/translation.json\n- script/alpha.sh\n' >"$FAKE/issue-43.md"
jq -n '[{number: 44, body: "x", files: [{path: "i18n/en/translation.json"}, {path: "script/alpha.sh"}]}]' >"$FAKE/prs.json"
run 43
if [ "$rc" -eq 1 ] && grep -qF "overlap: script/alpha.sh" <<<"$out" && grep -qF "ignored shared path: i18n/en/translation.json" <<<"$out"; then ok "an overlap on a file that is not shared is still refused"; else bad "non-shared still refused (rc=$rc, $out)"; fi

printf 'x\n\n## Allowed files\n- i18n/\n' >"$FAKE/issue-45.md"
jq -n '[{number: 46, body: "x", files: [{path: "i18n/en/translation.json"}, {path: "i18n/en/other.json"}]}]' >"$FAKE/prs.json"
run 45
if [ "$rc" -eq 1 ] && grep -qF "overlap: i18n/en/other.json" <<<"$out"; then ok "a shared file does not stop the check on a later file under the same directory entry"; else bad "dir after shared (rc=$rc, $out)"; fi

echo '{"overlap_shared_paths": ["**/translation.json"]' >"$FLEET_WATCH_CONFIG"
printf 'x\n\n## Allowed files\n- i18n/en/translation.json\n' >"$FAKE/issue-47.md"
run 47
[ "$rc" -eq 1 ] && ok "a bad config file ignores no path" || bad "bad config (rc=$rc, $out)"
unset FLEET_WATCH_CONFIG

# locale dictionaries are exempt by default, with no config (#2521)
export FLEET_WATCH_CONFIG="$TMP/none.json"
L=web/src/app/i18n/locales
for form in "- $L/tw/translation.json
- $L/en/translation.json
- $L/jp/translation.json" "- \`$L/{tw,en,jp}/translation.json\`" "- locales/en/translation.json"; do
  printf 'x\n\n## Allowed files\n%s\n' "$form" >"$FAKE/issue-70.md"
  jq -n --arg b "## Allowed files
$form" '[{number: 71, body: $b}]' >"$FAKE/inflight.json"
  echo '[]' >"$FAKE/prs.json"
  run 70
  [ "$rc" -eq 0 ] && grep -qF "ignored shared path:" <<<"$out" && ok "locale-only issue overlap is allowed: ${form%%$'\n'*}" || bad "locale issue (rc=$rc, $out)"
done

echo '[]' >"$FAKE/inflight.json"
printf 'x\n\n## Allowed files\n- %s/tw/translation.json\n- %s/en/translation.json\n' "$L" "$L" >"$FAKE/issue-72.md"
jq -n --arg l "$L" '[{number: 73, body: "x", files: [{path: ($l + "/tw/translation.json")}, {path: ($l + "/en/translation.json")}]}]' >"$FAKE/prs.json"
run 72
[ "$rc" -eq 0 ] && grep -qF "ignored shared path:" <<<"$out" && ok "locale-only open PR overlap is allowed" || bad "locale PR (rc=$rc, $out)"

echo '[]' >"$FAKE/prs.json"
for code in web/src/a.ts web/src/b.tsx changelog.d/1-x.md "$L/en/other.json"; do
  printf 'x\n\n## Allowed files\n- %s/en/translation.json\n- %s\n' "$L" "$code" >"$FAKE/issue-74.md"
  jq -n --arg b "## Allowed files
- $L/en/translation.json
- $code" '[{number: 75, body: $b}]' >"$FAKE/inflight.json"
  run 74
  [ "$rc" -eq 1 ] && grep -qF "overlap: $code" <<<"$out" && ok "a shared $code still overlaps beside a locale file" || bad "code overlap $code (rc=$rc, $out)"
done
unset FLEET_WATCH_CONFIG

# literal <issue> placeholder in changelog fragment does not overlap (#2126)
echo '[]' >"$FAKE/inflight.json"; echo '[]' >"$FAKE/prs.json"
printf 'x\n\n## Allowed files\n- script/alpha.sh\n- changelog.d/<issue>-*.md\n' >"$FAKE/issue-50.md"
jq -n '[{number: 51, body: "## Allowed files\n- script/beta.sh\n- changelog.d/<issue>-*.md\n"}]' >"$FAKE/inflight.json"
run 50
[ "$rc" -eq 0 ] && ok "two specs whose only shared entry is changelog.d/<issue>-*.md do not overlap" || bad "placeholder overlap (rc=$rc, $out)"

jq -n '[{number: 52, body: "## Allowed files\n- script/alpha.sh\n- changelog.d/<issue>-*.md\n"}]' >"$FAKE/inflight.json"
run 50
[ "$rc" -eq 1 ] && grep -qF "overlap: script/alpha.sh" <<<"$out" && ok "two specs that share a real path are still refused" || bad "shared real path still refused (rc=$rc, $out)"

echo '[]' >"$FAKE/inflight.json"; echo '[]' >"$FAKE/prs.json"
printf 'x\n\n## Allowed files\n- script/gamma.sh\n- changelog.d/<issue>-*.md\n' >"$FAKE/issue-53.md"
jq -n '[{number: 54, body: "## Allowed files\n- changelog.d/<issue>-*.md\n"}]' >"$FAKE/inflight.json"
jq -n '[{number: 55, body: "x", files: [{path: "changelog.d/<issue>-*.md"}]}]' >"$FAKE/prs.json"
run 53
if [ "$rc" -eq 0 ] && ! grep -qF "changelog.d/<issue>" <<<"$out"; then ok "in-progress issue and open PR fixture carrying only placeholder print no changelog.d/<issue> overlap line"; else bad "placeholder only in-flight and PR (rc=$rc, $out)"; fi

# stale in-progress labels with --live-issues (#2453)
echo '[]' >"$FAKE/prs.json"
printf 'x\n\n## Allowed files\n- i18n/en/translation.json\n' >"$FAKE/issue-60.md"
jq -n '[{number: 61, body: "## Allowed files\n- i18n/en/translation.json\n", labels: [{name: "status:進行中"}]},
        {number: 62, body: "## Allowed files\n- i18n/en/translation.json\n", labels: [{name: "tracking"}, {name: "status:進行中"}]}]' >"$FAKE/inflight.json"
run --live-issues 61 60
if [ "$rc" -eq 1 ] && grep -qF "#61" <<<"$out" && grep -qF "skipped tracking epic: #62" <<<"$out"; then ok "a live worker still blocks; a tracking epic is skipped"; else bad "live blocks (rc=$rc, $out)"; fi

run --live-issues 61,62 60
if [ "$rc" -eq 1 ] && grep -qF "in-progress issue #61" <<<"$out" && ! grep -qF "in-progress issue #62" <<<"$out"; then ok "a tracking epic with a live worker is still skipped"; else bad "live tracking epic (rc=$rc, $out)"; fi

run --live-issues "" 60
if [ "$rc" -eq 0 ] && grep -qF "skipped stale in-progress: #61" <<<"$out"; then ok "zero live workers: stale in-progress labels are allowed and logged"; else bad "stale allowed (rc=$rc, $out)"; fi

run 60
[ "$rc" -eq 1 ] && ok "no --live-issues keeps every in-progress issue blocking" || bad "fallback (rc=$rc, $out)"

jq -n '[{number: 63, body: "x", files: [{path: "i18n/en/translation.json"}]}]' >"$FAKE/prs.json"
run --live-issues "" 60
if [ "$rc" -eq 1 ] && grep -qF "PR #63" <<<"$out"; then ok "an open PR overlap blocks even with zero live workers"; else bad "PR still blocks (rc=$rc, $out)"; fi


# live_issue_numbers skips a worker whose projection.liveness.verdict is not live (#2453)
WS="$ROOT/script/worker-startup.sh"
cat >"$TMP/bin/orca" <<'ORCA'
#!/usr/bin/env bash
case "$2" in
  task-list) cat "$FAKE/tasks.json" ;;
  worker-list) cat "$FAKE/workers.json" ;;
  *) exit 1 ;;
esac
ORCA
chmod +x "$TMP/bin/orca"
jq -n '{ok: true, result: {tasks: [
  {id: "t1", title: "#71|fullstack-dev", spec: ""},
  {id: "t2", title: "#72|fullstack-dev", spec: ""},
  {id: "t3", title: "#73|fullstack-dev", spec: ""}]}}' >"$FAKE/tasks.json"
jq -n '{ok: true, result: {workers: [
  {taskId: "t1", state: "ready", projection: {liveness: {verdict: "exited"}}},
  {taskId: "t2", state: "ready", projection: {liveness: {verdict: "live"}}},
  {taskId: "t3", state: "ready", liveness: "exited"}]}}' >"$FAKE/workers.json"
awk '
  /^worker_liveness_py=/,/^'\''$/ { print; next }
  /^fleet_worker_pages\(\)/,/^}$/ { print; next }
  /^live_issue_numbers\(\)/,/^}$/ { print }
' "$WS" >"$TMP/live.sh"
live=$(orca="$TMP/bin/orca" python3=python3 bash -c '. "$1"; live_issue_numbers run' _ "$TMP/live.sh")
[ "$live" = "72" ] && ok "live_issue_numbers drops a ready worker whose projection verdict is exited" || bad "live_issue_numbers (got '$live', want 72)"

# uncaught error in the Python step exits 2 ("check could not run"), never 1 (#3638)
jq -n '[{number: "bad", body: "## Allowed files\n- script/alpha.sh\n"}]' >"$FAKE/inflight.json"
echo '[]' >"$FAKE/prs.json"
run 10
if [ "$rc" -eq 2 ] && grep -qF "check could not run" <<<"$out" && ! grep -qF "overlap found" <<<"$out"; then
  ok "uncaught Python error on bad inflight issue exits 2 with check could not run"
else
  bad "uncaught inflight error (rc=$rc, $out)"
fi

echo '[]' >"$FAKE/inflight.json"
jq -n '[{number: "bad", body: "x", files: [{path: "script/alpha.sh"}]}]' >"$FAKE/prs.json"
run 10
if [ "$rc" -eq 2 ] && grep -qF "check could not run" <<<"$out" && ! grep -qF "overlap found" <<<"$out"; then
  ok "uncaught Python error on bad open PR exits 2 with check could not run"
else
  bad "uncaught PR error (rc=$rc, $out)"
fi

run
[ "$rc" -eq 2 ] && ok "no arguments is a usage error" || bad "usage (rc=$rc)"

echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
