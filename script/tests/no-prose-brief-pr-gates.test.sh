#!/usr/bin/env bash
# Fail-first tests for /no-prose Batch 3 rules R15-R18 in script/brief-lint.sh,
# script/pr-body-gate.py, and script/check-pr-body.sh (#3182).
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib/asdf-pin.sh
. "$here/lib/asdf-pin.sh"
lint="$root/script/brief-lint.sh"
gate="$root/script/pr-body-gate.py"
check_pr="$root/script/check-pr-body.sh"

tmp=$(cd -P "$(mktemp -d)" && pwd)
trap 'rm -rf "$tmp"' EXIT
export FLEET_WATCH_LOG_PATH="$tmp/fleet-watch.log"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

# Stub gh for check-pr-body.sh linked-issue lookup.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<EOS
#!/usr/bin/env bash
n=\${2##*/}
case "\$*" in
  *".body"*) [ -f "$tmp/issue-\$n.md" ] && cat "$tmp/issue-\$n.md"; exit 0 ;;
  *) echo "\$n" ;;
esac
EOS
chmod +x "$tmp/bin/gh"
PATH="$tmp/bin:$PATH"

run_lint() {
  local f=$1; shift
  out=$(bash "$lint" "$@" "$f" 2>"$tmp/lint.err"); ec=$?
  err=$(cat "$tmp/lint.err")
}

run_lint_repo() {
  local f=$1 repo=$2
  out=$(bash "$lint" "$f" "$repo" 2>"$tmp/lint.err"); ec=$?
  err=$(cat "$tmp/lint.err")
}

run_gate() {
  local body_file=$1; shift
  out=$(python3 "$gate" "$@" <"$body_file" 2>"$tmp/gate.err"); ec=$?
  err=$(cat "$tmp/gate.err")
}

run_check_pr() {
  out=$(cd "$tmp" && bash "$check_pr" "$@" 2>"$tmp/cpr.err"); ec=$?
  err=$(cat "$tmp/cpr.err")
}

# ---------------------------------------------------------------------------
# R15 (brief-lint.sh)
# ---------------------------------------------------------------------------

# R15(1): Role: secops-finops briefs require Threat model:
cat >"$tmp/r15-secops-missing.md" <<'EOF'
Refs #101
Role: secops-finops

## Acceptance
- [ ] Verify tenant boundary rejects cross-store read.

## Out of scope
Unrelated files.

## Allowed files
- web/src/lib/auth/check.ts

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r15-secops-missing.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Threat model:"* ]]; then
  ok "R15(1): secops-finops brief without Threat model: fails"
else
  bad "R15(1): secops-finops without Threat model: (ec=$ec, out=$out)"
fi

{ cat "$tmp/r15-secops-missing.md"; printf '\nThreat model:\n'; } >"$tmp/r15-secops-empty.md"
run_lint "$tmp/r15-secops-empty.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Threat model:"* ]]; then
  ok "R15(1): secops-finops brief with empty Threat model: fails"
else
  bad "R15(1): secops-finops empty Threat model: (ec=$ec, out=$out)"
fi

{ cat "$tmp/r15-secops-missing.md"; printf '\nThreat model: authenticated staff probing another storeId\n'; } >"$tmp/r15-secops-ok.md"
run_lint "$tmp/r15-secops-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R15(1): secops-finops brief with Threat model: passes"
else
  bad "R15(1): secops-finops with Threat model: (ec=$ec, out=$out, err=$err)"
fi

# R15(1) rework: real build_secops_spec (Type: verify) from fleet-watch.py passes with exit 0;
# Role: secops-finops with Type: build and no Threat model: still fails.
secops_spec_file="$tmp/r15-fleet-secops.md"
python3 - "$root/script/fleet-watch.py" "$secops_spec_file" <<'PY'
import importlib.util, os, pathlib, sys
fw_path, out_path = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location('fleet_watch_ro', fw_path)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
sp = fw.build_secops_spec('mingster/dotfiles', {'number': 42, 'headRefOid': 'a' * 40}, ('claude', 'claude-opus-5-5'), '.', '')
try:
    pathlib.Path(out_path).write_text(pathlib.Path(sp).read_text(encoding='utf-8'), encoding='utf-8')
finally:
    os.unlink(sp)
PY
run_lint "$secops_spec_file"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R15(1): real build_secops_spec (Type: verify) from fleet-watch.py passes"
else
  bad "R15(1): real build_secops_spec from fleet-watch.py (ec=$ec, out=$out, err=$err)"
fi

cat >"$tmp/r15-secops-build-missing.md" <<'EOF'
Refs #101
Type: build
Role: secops-finops
Tests: web/src/lib/auth/check.test.ts

## Acceptance
- [ ] Reject cross-store reads in auth check.

## Out of scope
Unrelated files.

## Allowed files
- web/src/lib/auth/check.ts

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r15-secops-build-missing.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"secops-finops brief requires a Threat model: line"* ]]; then
  ok "R15(1): secops-finops Type: build without Threat model: fails with secops message"
else
  bad "R15(1): secops-finops Type: build without Threat model: (ec=$ec, out=$out)"
fi

cat >"$tmp/r15-secops-build-green.md" <<'EOF'
Refs #101
Type: build
Role: secops-finops
Tests: web/src/lib/auth/check.test.ts
Threat model: authenticated staff probing another storeId

## Acceptance
- [ ] Reject cross-store reads in auth check.

## Out of scope
Unrelated files.

## Allowed files
- web/src/lib/auth/check.ts

Grill approved: owner 2026-12-29

## Verify
GitHub Checks are green at head.
EOF
run_lint "$tmp/r15-secops-build-green.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Verify must run script/checks-local.sh"* ]]; then
  ok "R15(1): secops-finops Type: build still requires checks-local.sh even with GitHub Checks are green"
else
  bad "R15(1): secops-finops Type: build green check bypass (ec=$ec, out=$out)"
fi

# R15(2): All UI briefs (not only storeAdmin) require Mobile parity:
cat >"$tmp/r15-ui-noparity.md" <<'EOF'
Refs #102

## Acceptance
- [ ] Storefront header shows store status cleanly.
- [ ] Screenshot at 390x844 confirms no overflow.

## Out of scope
Checkout logic.

## Allowed files
- web/src/app/s/[storeId]/page.tsx

Grill approved: owner 2026-12-29
UI-MOCKUP: PASS

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r15-ui-noparity.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Mobile parity:"* ]]; then
  ok "R15(2): non-storeAdmin UI brief without Mobile parity: fails"
else
  bad "R15(2): non-storeAdmin UI brief without Mobile parity: (ec=$ec, out=$out)"
fi
run_lint "$tmp/r15-ui-noparity.md" --issue-body
if [ "$ec" -eq 1 ] && [[ "$out" == *"Mobile parity:"* ]]; then
  ok "R15(2): non-storeAdmin UI issue body without Mobile parity: fails"
else
  bad "R15(2): non-storeAdmin UI issue body without Mobile parity: (ec=$ec, out=$out)"
fi

{ cat "$tmp/r15-ui-noparity.md"; printf '\nMobile parity: paired #202\n'; } >"$tmp/r15-ui-parity-ok.md"
run_lint "$tmp/r15-ui-parity-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R15(2): non-storeAdmin UI brief with Mobile parity: passes"
else
  bad "R15(2): non-storeAdmin UI brief with Mobile parity: (ec=$ec, out=$out, err=$err)"
fi

# R15(3): App UI files (.tsx, .swift, .kt) require UI-MOCKUP: PASS or UX reviewed: exempt (Sales reviewed: cannot bypass)
for ui_file in 'web/src/app/s/[storeId]/page.tsx' 'ios/App/LoginView.swift' 'android/app/src/main/ui/LoginScreen.kt'; do
  cat >"$tmp/r15-sales-bypass.md" <<EOF
Refs #103
Simulator: no

## Acceptance
- [ ] Render the updated header at 390x844.

## Out of scope
Backend endpoints.

## Allowed files
- $ui_file

Grill approved: owner 2026-12-29
Sales reviewed: Yes (bot:sales-agent)
Mobile parity: paired #203

## Verify
bash script/checks-local.sh
EOF
  run_lint "$tmp/r15-sales-bypass.md"
  if [ "$ec" -eq 1 ] && [[ "$out" == *"UI-MOCKUP: PASS"* ]] && [[ "$out" == *"UX reviewed: exempt"* ]]; then
    ok "R15(3): Sales reviewed: does not bypass UI review for $ui_file"
  else
    bad "R15(3): Sales reviewed: bypass for $ui_file (ec=$ec, out=$out)"
  fi

  sed 's/^Sales reviewed:.*$/UX reviewed: exempt (spacing token adjustment only)/' "$tmp/r15-sales-bypass.md" >"$tmp/r15-ux-exempt.md"
  run_lint "$tmp/r15-ux-exempt.md"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
    ok "R15(3): UX reviewed: exempt (<reason>) passes for $ui_file"
  else
    bad "R15(3): UX reviewed: exempt for $ui_file (ec=$ec, out=$out, err=$err)"
  fi

  sed 's/^Sales reviewed:.*$/UI-MOCKUP: PASS/' "$tmp/r15-sales-bypass.md" >"$tmp/r15-mockup-pass.md"
  run_lint "$tmp/r15-mockup-pass.md"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
    ok "R15(3): UI-MOCKUP: PASS passes for $ui_file"
  else
    bad "R15(3): UI-MOCKUP: PASS for $ui_file (ec=$ec, out=$out, err=$err)"
  fi
done

# Wording-only file still accepts Sales reviewed:
cat >"$tmp/r15-wording-sales.md" <<'EOF'
Refs #104

## Acceptance
- [ ] Update marketing headline copy.

## Out of scope
Layout components.

## Allowed files
- web/content/marketing.json

Grill approved: owner 2026-12-29
Sales reviewed: Yes (bot:sales-agent)

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r15-wording-sales.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R15(3): wording-only file still accepts Sales reviewed:"
else
  bad "R15(3): wording-only file with Sales reviewed: (ec=$ec, out=$out, err=$err)"
fi

# R15(4): non-sweep briefs mixing multiple platform test harnesses fail closed
cat >"$tmp/r15-multi-harness.md" <<'EOF'
Refs #105
Simulator: yes

## Acceptance
- [ ] Run web and mobile suites.

## Out of scope
Release docs.

## Allowed files
- src/feature.ts

Grill approved: owner 2026-12-29

## Verify
bunx playwright test e2e/home.spec.ts
xcodebuild test -scheme App -only-testing:AppTests/HomeTests
./gradlew testDebugUnitTest
bash script/checks-local.sh
EOF
run_lint "$tmp/r15-multi-harness.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"multiple platform test harnesses"* ]]; then
  ok "R15(4): non-sweep brief mixing Web + iOS + Android test harnesses fails"
else
  bad "R15(4): multi-harness brief (ec=$ec, out=$out)"
fi

cat >"$tmp/r15-two-harness.md" <<'EOF'
Refs #106

## Acceptance
- [ ] Run web and android tests.

## Out of scope
iOS app.

## Allowed files
- src/feature.ts

Grill approved: owner 2026-12-29

## Verify
bun test --isolate src/feature.test.ts
./gradlew testDebugUnitTest
bash script/checks-local.sh
EOF
run_lint "$tmp/r15-two-harness.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"multiple platform test harnesses"* ]]; then
  ok "R15(4): non-sweep brief mixing Web + Android test harnesses fails"
else
  bad "R15(4): two-harness brief (ec=$ec, out=$out)"
fi

cat >"$tmp/r15-single-harness.md" <<'EOF'
Refs #107

## Acceptance
- [ ] Run web tests only.

## Out of scope
xcodebuild test and ./gradlew testDebugUnitTest stay in paired issues.

## Allowed files
- src/feature.ts

Grill approved: owner 2026-12-29

## Verify
bun test --isolate src/feature.test.ts
bash script/checks-local.sh
EOF
run_lint "$tmp/r15-single-harness.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R15(4): single-platform harness brief passes (Out of scope mentions ignored)"
else
  bad "R15(4): single-harness brief (ec=$ec, out=$out, err=$err)"
fi

# ---------------------------------------------------------------------------
# R16 (brief-lint.sh)
# ---------------------------------------------------------------------------

# R16(1): UI form-submit briefs require payload fields, inline error, and focus behavior in ## Acceptance
cat >"$tmp/r16-form-missing.md" <<'EOF'
Refs #110

## Acceptance
- [ ] Form submit posts customer details to the create endpoint and shows 390x844 layout.

## Out of scope
Other pages.

## Allowed files
- web/src/app/s/[storeId]/booking-form.tsx

Grill approved: owner 2026-12-29
UI-MOCKUP: PASS
Mobile parity: paired #210

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-form-missing.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"payload fields"* ]] && [[ "$out" == *"inline error"* ]] && [[ "$out" == *"focus behavior"* ]]; then
  ok "R16(1): UI form-submit brief missing payload/inline-error/focus fails naming all three"
else
  bad "R16(1): UI form-submit missing items (ec=$ec, out=$out)"
fi

cat >"$tmp/r16-form-ok.md" <<'EOF'
Refs #110

## Acceptance
- [ ] Form submit sends server-required payload fields (`storeId`, `name`, `phone`) to the create endpoint.
- [ ] Missing or invalid fields render an inline error beside each field and move focus to the first invalid field.
- [ ] Screenshot at 390x844 confirms layout.

## Out of scope
Other pages.

## Allowed files
- web/src/app/s/[storeId]/booking-form.tsx

Grill approved: owner 2026-12-29
UI-MOCKUP: PASS
Mobile parity: paired #210

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-form-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(1): UI form-submit brief with payload fields, inline error, and focus behavior passes"
else
  bad "R16(1): UI form-submit complete (ec=$ec, out=$out, err=$err)"
fi

# R16(2): ## Fix round briefs require fail-first tests and Allowed files
cat >"$tmp/r16-fixround-bad.md" <<'EOF'
Refs #111
Role: qa-sdet

## Fix round
- Fix the broken parser edge case from the review comment.

## Acceptance
- [ ] Parser handles empty line.

## Out of scope
Other files.

## Allowed files
None

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-fixround-bad.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Fix round"* ]] && [[ "$out" == *"fail-first"* ]] && [[ "$out" == *"Allowed files"* ]]; then
  ok "R16(2): Fix round brief without fail-first tests and explicit Allowed files fails"
else
  bad "R16(2): Fix round bad (ec=$ec, out=$out)"
fi

cat >"$tmp/r16-fixround-ok.md" <<'EOF'
Refs #111

## Fix round
- Defect: empty line crashes parser.
- Fail-first test: add empty-line case to `src/parser.test.ts` and confirm it fails before fixing.

## Acceptance
- [ ] Fail-first test in `src/parser.test.ts` fails before the fix and passes after; malformed input is rejected.

## Out of scope
Other files.

## Allowed files
- src/parser.ts
- src/parser.test.ts

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-fixround-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(2): Fix round brief with fail-first test and explicit Allowed files passes"
else
  bad "R16(2): Fix round ok (ec=$ec, out=$out, err=$err)"
fi

# R16(3): briefs invoking agent-browser require --session
cat >"$tmp/r16-ab-nosession.md" <<'EOF'
Refs #112

## Acceptance
- [ ] Run `agent-browser open https://staging.example.com` and verify header.

## Out of scope
Other pages.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-ab-nosession.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"agent-browser"* ]] && [[ "$out" == *"--session"* ]]; then
  ok "R16(3): brief invoking agent-browser without --session fails"
else
  bad "R16(3): agent-browser without --session (ec=$ec, out=$out)"
fi

sed 's|agent-browser open|agent-browser --session pr112-check open|' "$tmp/r16-ab-nosession.md" >"$tmp/r16-ab-ok.md"
run_lint "$tmp/r16-ab-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(3): brief invoking agent-browser with --session passes"
else
  bad "R16(3): agent-browser with --session (ec=$ec, out=$out, err=$err)"
fi

sed 's|agent-browser open|agent-browser --session-foo open|' "$tmp/r16-ab-nosession.md" >"$tmp/r16-ab-badflag.md"
run_lint "$tmp/r16-ab-badflag.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"agent-browser"* ]] && [[ "$out" == *"--session"* ]]; then
  ok "R16(3): brief invoking agent-browser with --session-foo fails"
else
  bad "R16(3): agent-browser with --session-foo (ec=$ec, out=$out)"
fi

cat >"$tmp/r16-ab-codespan.md" <<'EOF'
Refs #112

## Acceptance
- [ ] (3) briefs invoking `agent-browser` require `--session`.

## Out of scope
Other pages.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-ab-codespan.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(3): issue #3182 Acceptance line with \`--session\` code span passes"
else
  bad "R16(3): --session code span (ec=$ec, out=$out, err=$err)"
fi

# R16(4): refuse unresolved template placeholders (<issue>, <pr>, <sha>) and /tmp/ scratch directives outside Context/Out of scope
for ph in 'See #<issue> for details.' 'Check PR #<pr> before push.' 'Verify commit <sha>.' 'Write logs to /tmp/qa-out.log.'; do
  cat >"$tmp/r16-bad-ph.md" <<EOF
Refs #113

## Acceptance
- [ ] $ph

## Out of scope
Other files.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
  run_lint "$tmp/r16-bad-ph.md"
  if [ "$ec" -eq 1 ] && { [[ "$out" == *"unresolved template placeholder"* ]] || [[ "$out" == *"/tmp/ scratch directive"* ]]; }; then
    ok "R16(4): refuses '$ph'"
  else
    bad "R16(4): should refuse '$ph' (ec=$ec, out=$out)"
  fi
done

# R16(4) rework: plain-text Refs owner/repo#<issue> and PR #<pr> at head <sha> still fail with exact messages.
cat >"$tmp/r16-plain-ph.md" <<'EOF'
Refs #113

## Acceptance
- [ ] Refs owner/repo#<issue>
- [ ] PR #<pr> at head <sha>

## Out of scope
Other files.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-plain-ph.md"
if [ "$ec" -eq 1 ] \
  && [[ "$out" == *"unresolved template placeholder (<issue>)"* ]] \
  && [[ "$out" == *"unresolved template placeholder (<pr>)"* ]] \
  && [[ "$out" == *"unresolved template placeholder (<sha>)"* ]]; then
  ok "R16(4): refuses plain-text <issue>, <pr>, and <sha> with exact messages"
else
  bad "R16(4): plain-text <issue>/<pr>/<sha> (ec=$ec, out=$out)"
fi

cat >"$tmp/r16-mixed-span-plain.md" <<'EOF'
Refs #113

## Acceptance
- [ ] Run `pr-review.sh <pr>` then update PR #<pr>.

## Out of scope
Other files.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-mixed-span-plain.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"unresolved template placeholder (<pr>)"* ]]; then
  ok "R16(4): refuses plain-text <pr> even when another <pr> is inside backticks on the same line"
else
  bad "R16(4): mixed span and plain <pr> (ec=$ec, out=$out)"
fi

# R16(4) rework: real backlog_sweep_brief from fleet-watch.py with placeholders filled passes.
sweep_brief_file="$tmp/r16-fleet-sweep.md"
python3 - "$root/script/fleet-watch.py" "$sweep_brief_file" <<'PY'
import importlib.util, pathlib, sys
fw_path, out_path = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location('fleet_watch_ro', fw_path)
fw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fw)
pathlib.Path(out_path).write_text(
    fw.backlog_sweep_brief({}, 5),
    encoding='utf-8',
)
PY
run_lint "$sweep_brief_file"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(4): real backlog_sweep_brief from fleet-watch.py passes"
else
  bad "R16(4): real backlog_sweep_brief from fleet-watch.py (ec=$ec, out=$out, err=$err)"
fi

# R16(4) rework: issue #3182 Acceptance text (placeholders inside inline code spans) has no unresolved placeholder error.
cat >"$tmp/r16-issue-3182.md" <<'EOF'
Owner-approved `/no-prose` Batch 3 brief and PR body gate rules `R15`, `R16`, `R17`, and `R18`.

Grill approved: owner approved 2026-12-29

## Allowed files
- `script/brief-lint.sh`

## Out of scope
- Do not edit decision scripts.

## Acceptance
- [ ] Encode `R16` in `script/brief-lint.sh`: (1) UI form-submit briefs require payload fields, inline error, and focus behavior in `## Acceptance`; (2) `## Fix round` briefs require fail-first tests and `Allowed files`; (3) briefs invoking `agent-browser` require `--session`; (4) refuse unresolved template placeholders (`<issue>`, `<pr>`, `<sha>`) and `/tmp/` scratch directives outside Context/Out of scope; (5) warn/guard DELTA walk briefs exceeding scope cap.

## Verify
- `bash script/checks-local.sh`
EOF
run_lint "$tmp/r16-issue-3182.md" --issue-body
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(4): issue #3182 style body with backticked placeholders and \`--session\` passes"
else
  bad "R16(4): issue #3182 style body (ec=$ec, out=$out)"
fi

# R16(3)&(4) rework: fleet-built canned rework briefs paste FAIL receipts verbatim and skip R16(3) and R16(4);
# the exact same text inside a normal build brief still fails closed.
cat >"$tmp/r16-canned-rework.md" <<'EOF'
Refs o/r#1
Rework o/r PR #1 head abc

## Acceptance
- [ ] the failing check passes

Review: FAIL said <issue> is refused; log /tmp/fgh; ran agent-browser open https://example.com

## Out of scope
files outside this PR

## Allowed files
- script/a.sh

Grill approved: fleet-watch rework of PR #1, issue Grill carries over

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-canned-rework.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(3)&(4): canned rework brief with pasted FAIL receipt (<issue>, /tmp/, agent-browser) passes"
else
  bad "R16(3)&(4): canned rework brief (ec=$ec, out=$out, err=$err)"
fi

sed 's/^Grill approved:.*$/Grill approved: owner 2026-12-29/' "$tmp/r16-canned-rework.md" >"$tmp/r16-noncanned-rework.md"
run_lint "$tmp/r16-noncanned-rework.md"
if [ "$ec" -eq 1 ] \
  && [[ "$out" == *"agent-browser requires --session"* ]] \
  && [[ "$out" == *"unresolved template placeholder (<issue>)"* ]] \
  && [[ "$out" == *"/tmp/ scratch directive (/tmp/fgh)"* ]]; then
  ok "R16(3)&(4): non-canned build brief with same pasted receipt text still fails closed"
else
  bad "R16(3)&(4): non-canned build brief (ec=$ec, out=$out)"
fi

cat >"$tmp/r16-fenced-ph.md" <<'EOF'
Refs #114

## Acceptance
- [ ] Follow the command pattern:

```bash
gh issue edit <issue> --body-file body.md
pr-review.sh <pr> <sha>
```

## Out of scope
Other files.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-fenced-ph.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(4): command placeholders inside fenced block pass"
else
  bad "R16(4): fenced command placeholders (ec=$ec, out=$out, err=$err)"
fi

cat >"$tmp/r16-ph-ctx-oos.md" <<'EOF'
Refs #114

## Context
Earlier templates used <issue>, <pr>, <sha> and wrote scratch logs to /tmp/old.log.

## Acceptance
- [ ] Write scratch output under `~/.cache/agent-team/tmp/run-114.log`.

## Out of scope
Cleaning legacy /tmp/old.log or replacing <issue> in archived templates.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-ph-ctx-oos.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(4): placeholders and /tmp/ inside Context/Out of scope plus ~/.cache/agent-team/tmp/ pass"
else
  bad "R16(4): Context/Out of scope exception (ec=$ec, out=$out, err=$err)"
fi

# R16(4) #3203: injected worker-preamble.py kickoff paths under temp HOME pass; real /tmp/ scratch directives still fail closed.
cat >"$tmp/r16-temp-home-kickoff.md" <<'EOF'
Read /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/worker.md before anything else.

Read these files before any work:
- /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/SKILL.md
- /tmp/tmp.abc/pinned-home/.agents/skills/orca-adapter/ORCA-ADAPTER.md

Refs #3203

## Acceptance
- [ ] Update R16(4) so injected temp-HOME kickoff paths pass and real scratch directives are rejected.

## Out of scope
Other scripts.

## Allowed files
- script/brief-lint.sh

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-temp-home-kickoff.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(4) #3203: injected worker-preamble.py kickoff /.agents/skills/ paths under /tmp/ pass"
else
  bad "R16(4) #3203: injected kickoff paths under /tmp/ (ec=$ec, out=$out, err=$err)"
fi

cat >"$tmp/r16-temp-home-role.md" <<'EOF'
Read /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/worker.md before anything else.

Read these files before any work:
- /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/SKILL.md
- /tmp/tmp.abc/pinned-home/.agents/skills/orca-adapter/ORCA-ADAPTER.md
- /tmp/tmp.abc/pinned-home/.claude/agents/release-manager.md

Refs #3203
Role: release-manager

## Acceptance
- [ ] Confirm kickoff role bullet under temp HOME passes.

## Out of scope
Other scripts.

## Allowed files
None

## Verify
bash script/checks-local.sh
EOF
out=$(HOME=/tmp/tmp.abc/pinned-home bash "$lint" "$tmp/r16-temp-home-role.md" 2>"$tmp/lint.err"); ec=$?
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R16(4) #3203: injected kickoff role bullet under temp HOME passes"
else
  bad "R16(4) #3203: injected kickoff role bullet under temp HOME (ec=$ec, out=$out)"
fi

out=$(HOME=/Users/not-tmp bash "$lint" "$tmp/r16-temp-home-role.md" 2>"$tmp/lint.err"); ec=$?
if [ "$ec" -eq 1 ] && [[ "$out" == *"/tmp/ scratch directive (/tmp/tmp.abc/pinned-home/.claude/agents/release-manager.md)"* ]]; then
  ok "R16(4) #3203: .claude/agents path outside current HOME still fails closed"
else
  bad "R16(4) #3203: .claude/agents outside current HOME (ec=$ec, out=$out)"
fi

for bad_tmp in \
  'Write scratch output to /tmp/foo.txt.' \
  'Write output to /tmp/report.md' \
  'Save screenshot under /tmp/qa-foo' \
  'Write scratch to /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/worker.md'; do
  cat >"$tmp/r16-temp-home-bad.md" <<EOF
Read /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/worker.md before anything else.

Refs #3203

## Acceptance
- [ ] $bad_tmp (rejected when invalid).

## Out of scope
Other scripts.

## Allowed files
- script/brief-lint.sh

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
  run_lint "$tmp/r16-temp-home-bad.md"
  if [ "$ec" -eq 1 ] && [[ "$out" == *"/tmp/ scratch directive"* ]]; then
    ok "R16(4) #3203: rejects real /tmp/ directive '$bad_tmp'"
  else
    bad "R16(4) #3203: should reject '$bad_tmp' (ec=$ec, out=$out)"
  fi
done

# Line-start trailing-directive and parent-traversal kickoff lines must fail closed (not hidden behind '- [ ] ').
while IFS='|' read -r bad_line bad_tok label; do
  cat >"$tmp/r16-temp-home-kickoff-bad.md" <<EOF
$bad_line

Refs #3203

## Acceptance
- [ ] Confirm malformed kickoff lines are rejected.

## Out of scope
Other scripts.

## Allowed files
- script/brief-lint.sh

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
  run_lint "$tmp/r16-temp-home-kickoff-bad.md"
  if [ "$ec" -eq 1 ] && [[ "$out" == *"/tmp/ scratch directive ($bad_tok)"* ]]; then
    ok "R16(4) #3203: rejects line-start $label"
  else
    bad "R16(4) #3203: should reject line-start $label (ec=$ec, out=$out)"
  fi
done <<'EOF'
Read /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/worker.md before anything else. Write /tmp/foo.txt|/tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/worker.md|Read kickoff with trailing /tmp/ directive
Read /tmp/tmp.abc/../etc/.agents/skills/poteto-mode/worker.md before anything else.|/tmp/tmp.abc/../etc/.agents/skills/poteto-mode/worker.md|Read kickoff with /../ parent traversal
- /tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/SKILL.md extra|/tmp/tmp.abc/pinned-home/.agents/skills/poteto-mode/SKILL.md|bullet kickoff with trailing text
- /tmp/tmp.abc/../etc/.agents/skills/poteto-mode/SKILL.md|/tmp/tmp.abc/../etc/.agents/skills/poteto-mode/SKILL.md|bullet kickoff with /../ parent traversal
EOF

cat >"$tmp/r16-temp-home-nonkickoff.md" <<'EOF'
Refs #3203

## Acceptance
- [ ] Write output to /tmp/tmp.abc/pinned-home/report.md and reject invalid input.

## Out of scope
Other scripts.

## Allowed files
- script/brief-lint.sh

Grill approved: owner 2026-12-29

## Verify
bash script/checks-local.sh
EOF
out=$(HOME=/tmp/tmp.abc/pinned-home bash "$lint" "$tmp/r16-temp-home-nonkickoff.md" 2>"$tmp/lint.err"); ec=$?
if [ "$ec" -eq 1 ] && [[ "$out" == *"/tmp/ scratch directive (/tmp/tmp.abc/pinned-home/report.md)"* ]]; then
  ok "R16(4) #3203: non-kickoff path inside temp HOME still fails closed"
else
  bad "R16(4) #3203: non-kickoff path inside temp HOME (ec=$ec, out=$out)"
fi

# R16(5): warn/guard DELTA walk briefs exceeding scope cap
cat >"$tmp/r16-delta-over.md" <<'EOF'
Refs #115
Role: qa-sdet
Mode: delta

## Walk units
- Unit 1: Ordering checkout
- Unit 2: Reservations calendar
- Unit 3: Membership points
- Unit 4: Settings and hours

## Acceptance
- [ ] Run DELTA walk across all 6 missions.

## Out of scope
Production writes.

## Allowed files
None

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-delta-over.md"
if [ "$ec" -eq 0 ] && [[ "$err" == *"warning: DELTA walk brief exceeds scope cap"* ]]; then
  ok "R16(5): oversized DELTA walk brief emits scope-cap warning on stderr"
else
  bad "R16(5): oversized DELTA walk brief (ec=$ec, out=$out, err=$err)"
fi

cat >"$tmp/r16-delta-ok.md" <<'EOF'
Refs #116
Role: qa-sdet
Mode: delta

## Walk units
- Unit 1: Ordering checkout

## Acceptance
- [ ] Run DELTA walk on changed checkout screen.

## Out of scope
Production writes.

## Allowed files
None

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r16-delta-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then
  ok "R16(5): bounded DELTA walk brief passes with no warning"
else
  bad "R16(5): bounded DELTA walk brief (ec=$ec, out=$out, err=$err)"
fi

# ---------------------------------------------------------------------------
# R17 (brief-lint.sh)
# ---------------------------------------------------------------------------

# R17(a): New Store Admin route requires all 5 Store Admin route registry files in Allowed files
cat >"$tmp/r17-route-missing.md" <<'EOF'
Refs #120

## Acceptance
- [ ] Add new Store Admin route for gift cards and verify at 390x844.

## Out of scope
Mobile app screens.

## Allowed files
- web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/gift-cards/page.tsx

Grill approved: owner 2026-12-29
UI-MOCKUP: PASS
Mobile parity: deferred #220

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r17-route-missing.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"store-admin-breadcrumb.tsx"* ]] && [[ "$out" == *"draft-page-help.ts"* ]] \
  && [[ "$out" == *"store-ai-page-context.ts"* ]] && [[ "$out" == *"platform-faq-install.ts"* ]] \
  && [[ "$out" == *"help-chat-route-key.ts"* ]]; then
  ok "R17: new Store Admin route missing all 5 registry files fails naming each"
else
  bad "R17: new Store Admin route missing registry files (ec=$ec, out=$out)"
fi

cat >"$tmp/r17-route-ok.md" <<'EOF'
Refs #120

## Acceptance
- [ ] Add new Store Admin route for gift cards and verify at 390x844.

## Out of scope
Mobile app screens.

## Allowed files
- web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/gift-cards/page.tsx
- web/src/app/storeAdmin/(dashboard)/[storeId]/(routes)/components/store-admin-breadcrumb.tsx
- web/src/lib/platform-help/draft-page-help.ts
- web/src/lib/platform-help/store-ai-page-context.ts
- web/src/lib/platform-help/platform-faq-install.ts
- web/src/lib/help-chat/help-chat-route-key.ts

Grill approved: owner 2026-12-29
UI-MOCKUP: PASS
Mobile parity: deferred #220

## Verify
bash script/checks-local.sh
EOF
run_lint "$tmp/r17-route-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R17: new Store Admin route with all 5 registry files passes"
else
  bad "R17: new Store Admin route complete (ec=$ec, out=$out, err=$err)"
fi

# R17(b): Project hook .agents/brief-lint-extra.sh is invoked when present in target repo
mkdir -p "$tmp/hook-repo/.agents"
cat >"$tmp/hook-repo/.agents/brief-lint-extra.sh" <<'EOF'
#!/usr/bin/env bash
if ! grep -q 'Custom-Token:' "$1"; then
  echo "brief-lint-extra: missing Custom-Token: header"
  exit 1
fi
exit 0
EOF
chmod +x "$tmp/hook-repo/.agents/brief-lint-extra.sh"

cat >"$tmp/r17-hook-miss.md" <<'EOF'
Refs #121

## Acceptance
- [ ] Do the task.

## Out of scope
Other files.

## Allowed files
- docs/a.md

Grill approved: owner 2026-12-29

## Verify
echo ok
EOF
run_lint_repo "$tmp/r17-hook-miss.md" "$tmp/hook-repo"
if [ "$ec" -eq 1 ] && [[ "$out" == *"brief-lint-extra: missing Custom-Token: header"* ]]; then
  ok "R17: project hook .agents/brief-lint-extra.sh failure fails closed"
else
  bad "R17: project hook failure (ec=$ec, out=$out)"
fi

{ cat "$tmp/r17-hook-miss.md"; printf '\nCustom-Token: yes\n'; } >"$tmp/r17-hook-ok.md"
run_lint_repo "$tmp/r17-hook-ok.md" "$tmp/hook-repo"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R17: project hook .agents/brief-lint-extra.sh passes when satisfied"
else
  bad "R17: project hook pass (ec=$ec, out=$out, err=$err)"
fi

# ---------------------------------------------------------------------------
# R18 (pr-body-gate.py and check-pr-body.sh)
# ---------------------------------------------------------------------------

# R18(1a): Refuse host-local screenshot paths (/Users/, ~/, /tmp/) in ## Self-check
for bad_shot in '/Users/alice/shots/home.png' '~/shots/home.png' '/tmp/phone-390x844.png' '~/.cache/agent-team/screenshots/pr1/phone.png'; do
  cat >"$tmp/r18-shot-bad.md" <<EOF
Closes #50

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
- Checked page at 390x844: $bad_shot
\$ bash script/checks-local.sh
all checks passed
EOF
  run_gate "$tmp/r18-shot-bad.md"
  if [ "$ec" -eq 1 ] && [[ "$out" == *"host-local screenshot path"* ]]; then
    ok "R18(1): refuses host-local screenshot path $bad_shot"
  else
    bad "R18(1): should refuse $bad_shot (ec=$ec, out=$out)"
  fi
done

cat >"$tmp/r18-shot-ok.md" <<'EOF'
Closes #50

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
- Checked page at 390x844: ![phone](https://github.com/user-attachments/assets/abc-123.png)
$ bash ~/dotfiles/script/checks-local.sh
all checks passed
EOF
run_gate "$tmp/r18-shot-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R18(1): attached https screenshot and ~/dotfiles command pass"
else
  bad "R18(1): valid screenshot + ~/dotfiles command (ec=$ec, out=$out, err=$err)"
fi

# R18(1b) & R18(3): UI diff requires Mobile parity: AND real UI/interactive check (not only helper unit tests)
cat >"$tmp/r18-ui.diff" <<'EOF'
diff --git a/web/src/components/CartBanner.tsx b/web/src/components/CartBanner.tsx
--- a/web/src/components/CartBanner.tsx
+++ b/web/src/components/CartBanner.tsx
@@ -1,2 +1,3 @@
 export function CartBanner() {
+  const label = 'Cart';
   return <div>Cart</div>;
 }
EOF

cat >"$tmp/r18-ui-noparity.md" <<'EOF'
Closes #51

Builder: agent=claude model=claude-sonnet-5-5

## Readers
- CartBanner: covered by web/e2e/cart.spec.ts

## Self-check
$ bunx playwright test web/e2e/cart.spec.ts
1 passed (390x844 viewport verified)
EOF
run_gate "$tmp/r18-ui-noparity.md" --diff "$tmp/r18-ui.diff"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Mobile parity:"* ]]; then
  ok "R18(1): UI diff without Mobile parity: fails"
else
  bad "R18(1): UI diff without Mobile parity: (ec=$ec, out=$out)"
fi

cat >"$tmp/r18-ui-unitonly.md" <<'EOF'
Closes #51
Mobile parity: paired #61

Builder: agent=claude model=claude-sonnet-5-5

## Readers
- CartBanner: covered by web/src/lib/cart.test.ts

## Self-check
$ bun test --isolate web/src/lib/cart.test.ts
4 passed, 0 failed
EOF
run_gate "$tmp/r18-ui-unitonly.md" --diff "$tmp/r18-ui.diff"
if [ "$ec" -eq 1 ] && [[ "$out" == *"helper unit tests alone"* ]]; then
  ok "R18(3): UI diff with only helper unit tests in Self-check fails"
else
  bad "R18(3): UI diff unit-only Self-check (ec=$ec, out=$out)"
fi

cat >"$tmp/r18-ui-ok.md" <<'EOF'
Closes #51
Mobile parity: paired #61

Builder: agent=claude model=claude-sonnet-5-5

## Readers
- CartBanner: covered by web/e2e/cart.spec.ts

## Self-check
$ bunx playwright test web/e2e/cart.spec.ts
1 passed (390x844 viewport verified)
EOF
run_gate "$tmp/r18-ui-ok.md" --diff "$tmp/r18-ui.diff"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R18(1)&(3): UI diff with Mobile parity: and Playwright/390x844 check passes"
else
  bad "R18(1)&(3): UI diff complete (ec=$ec, out=$out, err=$err)"
fi

# R18(1) rework: non-UI Swift/Kotlin files containing lowercase "view" inside words pass without Mobile parity:;
# genuine UI Swift files (ios/Views/LoginView.swift) still fail without Mobile parity:.
cat >"$tmp/r18-nonui-body.md" <<'EOF'
Closes #51

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
$ bash script/checks-local.sh
all checks passed
EOF
for nonui_file in 'ios/Services/ReviewService.swift' 'OverviewRepository.kt'; do
  cat >"$tmp/r18-nonui.diff" <<EOF
diff --git a/$nonui_file b/$nonui_file
--- a/$nonui_file
+++ b/$nonui_file
@@ -1,2 +1,2 @@
-let a = 1
+let a = 2
EOF
  run_gate "$tmp/r18-nonui-body.md" --diff "$tmp/r18-nonui.diff"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
    ok "R18(1): non-UI file $nonui_file passes without Mobile parity:"
  else
    bad "R18(1): non-UI file $nonui_file without Mobile parity: (ec=$ec, out=$out, err=$err)"
  fi
done

cat >"$tmp/r18-ui-swift.diff" <<'EOF'
diff --git a/ios/Views/LoginView.swift b/ios/Views/LoginView.swift
--- a/ios/Views/LoginView.swift
+++ b/ios/Views/LoginView.swift
@@ -1,2 +1,2 @@
-let title = "Sign in"
+let title = "Log in"
EOF
run_gate "$tmp/r18-nonui-body.md" --diff "$tmp/r18-ui-swift.diff"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Mobile parity:"* ]]; then
  ok "R18(1): UI Swift file ios/Views/LoginView.swift without Mobile parity: fails"
else
  bad "R18(1): ios/Views/LoginView.swift without Mobile parity: (ec=$ec, out=$out)"
fi

# R18(2): Shared design token diff (Theme.swift, OpsStatus, globals.css) requires ## Affected baselines
for token_file in 'ios/App/Theme.swift' 'ios/App/OpsStatus.swift' 'web/src/app/globals.css'; do
  cat >"$tmp/r18-token.diff" <<EOF
diff --git a/$token_file b/$token_file
--- a/$token_file
+++ b/$token_file
@@ -1,2 +1,2 @@
-color: red;
+color: blue;
EOF
  cat >"$tmp/r18-token-bad.md" <<'EOF'
Closes #52
Mobile parity: paired #62

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
$ bunx playwright test web/e2e/theme.spec.ts
1 passed at 390x844
EOF
  run_gate "$tmp/r18-token-bad.md" --diff "$tmp/r18-token.diff"
  if [ "$ec" -eq 1 ] && [[ "$out" == *"## Affected baselines"* ]]; then
    ok "R18(2): shared design token diff ($token_file) without ## Affected baselines fails"
  else
    bad "R18(2): token diff without baselines ($token_file) (ec=$ec, out=$out)"
  fi

  { cat "$tmp/r18-token-bad.md"; printf '\n## Affected baselines\n- Hero order queue screen (before/after attached)\n'; } >"$tmp/r18-token-ok.md"
  run_gate "$tmp/r18-token-ok.md" --diff "$tmp/r18-token.diff"
  if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
    ok "R18(2): shared design token diff ($token_file) with ## Affected baselines passes"
  else
    bad "R18(2): token diff with baselines ($token_file) (ec=$ec, out=$out, err=$err)"
  fi
done

# R18(4): Each checked Acceptance item must have a command/output or n/a: <reason> in ## Self-check
cat >"$tmp/r18-acc-noproof.md" <<'EOF'
Closes #53

Builder: agent=claude model=claude-sonnet-5-5

## Acceptance
- [x] Parser rejects malformed lines cleanly.
- [x] Changelog fragment added for release.

## Self-check
- Parser rejects malformed lines cleanly: looks good to me
- Changelog fragment added for release: n/a: verified via git status
$ bash script/checks-local.sh
all checks passed
EOF
run_gate "$tmp/r18-acc-noproof.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Parser rejects malformed"* ]]; then
  ok "R18(4): checked Acceptance item without command/output or n/a: <reason> fails in pr-body-gate"
else
  bad "R18(4): checked Acceptance without proof (ec=$ec, out=$out)"
fi

cat >"$tmp/r18-acc-bare-na.md" <<'EOF'
Closes #53

Builder: agent=claude model=claude-sonnet-5-5

## Acceptance
- [x] Parser rejects malformed lines cleanly.

## Self-check
- Parser rejects malformed lines cleanly: n/a:
$ bash script/checks-local.sh
all checks passed
EOF
run_gate "$tmp/r18-acc-bare-na.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Parser rejects malformed"* ]]; then
  ok "R18(4): bare n/a: with no reason fails"
else
  bad "R18(4): bare n/a: (ec=$ec, out=$out)"
fi

cat >"$tmp/r18-acc-ok.md" <<'EOF'
Closes #53

Builder: agent=claude model=claude-sonnet-5-5

## Acceptance
- [x] Parser rejects malformed lines cleanly.
- [x] Changelog fragment added for release.

## Self-check
- Parser rejects malformed lines cleanly: `bash script/tests/parser.test.sh` -> 5 passed, 0 failed
- Changelog fragment added for release: n/a: static markdown fragment verified in git status
$ bash script/checks-local.sh
all checks passed
EOF
run_gate "$tmp/r18-acc-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R18(4): checked Acceptance items with command/output and n/a: <reason> pass in pr-body-gate"
else
  bad "R18(4): checked Acceptance with proof (ec=$ec, out=$out, err=$err)"
fi

# R18(4) via check-pr-body.sh linked issue Acceptance
cat >"$tmp/issue-53.md" <<'EOF'
## Acceptance
- [ ] Parser rejects malformed lines cleanly.
- [ ] Changelog fragment added for release.
EOF
run_check_pr "$tmp/r18-acc-noproof.md"
if [ "$ec" -eq 1 ]; then
  ok "R18(4): check-pr-body.sh refuses linked-issue box lacking command/output or n/a: <reason>"
else
  bad "R18(4): check-pr-body.sh linked-issue no proof (ec=$ec, out=$out, err=$err)"
fi
run_check_pr "$tmp/r18-acc-ok.md"
if [ "$ec" -eq 0 ]; then
  ok "R18(4): check-pr-body.sh passes linked-issue boxes with command/output and n/a: <reason>"
else
  bad "R18(4): check-pr-body.sh linked-issue ok (ec=$ec, out=$out, err=$err)"
fi
rm -f "$tmp/issue-53.md"

# R18(5): QR component diffs require QR decoded: verification
cat >"$tmp/r18-qr.diff" <<'EOF'
diff --git a/web/src/components/CheckInQrCode.tsx b/web/src/components/CheckInQrCode.tsx
--- a/web/src/components/CheckInQrCode.tsx
+++ b/web/src/components/CheckInQrCode.tsx
@@ -1,2 +1,3 @@
 export function CheckInQrCode() {
+  const url = 'https://example.com/checkin/1';
   return <svg />;
 }
EOF
cat >"$tmp/r18-qr-bad.md" <<'EOF'
Closes #54
Mobile parity: paired #64

Builder: agent=claude model=claude-sonnet-5-5

## Readers
- CheckInQrCode: covered by web/e2e/qr.spec.ts

## Self-check
$ bunx playwright test web/e2e/qr.spec.ts
1 passed at 390x844
EOF
run_gate "$tmp/r18-qr-bad.md" --diff "$tmp/r18-qr.diff"
if [ "$ec" -eq 1 ] && [[ "$out" == *"QR decoded:"* ]]; then
  ok "R18(5): QR component diff without QR decoded: fails"
else
  bad "R18(5): QR diff without QR decoded: (ec=$ec, out=$out)"
fi

{ cat "$tmp/r18-qr-bad.md"; printf '\nQR decoded: https://example.com/checkin/1 (HTTP 200 live check-in page)\n'; } >"$tmp/r18-qr-ok.md"
run_gate "$tmp/r18-qr-ok.md" --diff "$tmp/r18-qr.diff"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "R18(5): QR component diff with QR decoded: passes"
else
  bad "R18(5): QR diff with QR decoded: (ec=$ec, out=$out, err=$err)"
fi

# R18(6): Emit warning on stderr when PR body exceeds 60 lines (exit code unchanged)
{
  printf 'Closes #55\n\nBuilder: agent=claude model=claude-sonnet-5-5\n\n## Self-check\n$ bash script/checks-local.sh\nall checks passed\n\n## Notes\n'
  for i in $(seq 1 60); do
    printf -- '- log line %s\n' "$i"
  done
} >"$tmp/r18-long.md"
run_gate "$tmp/r18-long.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [[ "$err" == *"warning:"* ]] && [[ "$err" == *"60"* ]] && [[ "$err" == *"PR comment"* ]]; then
  ok "R18(6): PR body > 60 lines warns on stderr and keeps exit 0 in pr-body-gate.py"
else
  bad "R18(6): long PR body in pr-body-gate.py (ec=$ec, out=$out, err=$err)"
fi

run_check_pr "$tmp/r18-long.md"
if [ "$ec" -eq 0 ] && [[ "$err" == *"warning:"* ]] && [[ "$err" == *"60"* ]]; then
  ok "R18(6): PR body > 60 lines warns on stderr and keeps exit 0 in check-pr-body.sh"
else
  bad "R18(6): long PR body in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
fi

cat >"$tmp/r18-short.md" <<'EOF'
Closes #55

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
$ bash script/checks-local.sh
all checks passed
EOF
run_gate "$tmp/r18-short.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then
  ok "R18(6): concise PR body <= 60 lines emits no warning"
else
  bad "R18(6): concise PR body (ec=$ec, out=$out, err=$err)"
fi

# ---------------------------------------------------------------------------
# #3213: Align PR body gates and worker-startup guidance with worker.md ## Verification
# ---------------------------------------------------------------------------

# (1) Valid ## Verification PR body (worker.md headings, <=40 lines) passes pr-body-gate.py and check-pr-body.sh
cat >"$tmp/p3213-verify-ok.md" <<'EOF'
Closes #3213

## Why
Align PR body checks with worker.md Rule 8.

## What changed
- Accept ## Verification as primary heading and keep ## Self-check as legacy alias.

## Scope
- script/pr-body-gate.py, script/check-pr-body.sh, script/worker-startup.sh

## Verification
- `bash script/tests/no-prose-brief-pr-gates.test.sh` -> 55 passed, 0 failed
- `bash script/checks-local.sh` -> all checks passed

Builder: agent=claude model=claude-sonnet-5-5
EOF
run_gate "$tmp/p3213-verify-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ] && [ -z "$err" ]; then
  ok "#3213: valid ## Verification PR body (worker.md headings, <=40 lines) passes pr-body-gate.py"
else
  bad "#3213: valid ## Verification PR body in pr-body-gate.py (ec=$ec, out=$out, err=$err)"
fi
run_check_pr "$tmp/p3213-verify-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$err" ]; then
  ok "#3213: valid ## Verification PR body passes check-pr-body.sh"
else
  bad "#3213: valid ## Verification PR body in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
fi

# (2a) Invalid ## Verification WITHOUT command+output is rejected by both pr-body-gate.py and check-pr-body.sh
for case_pair in \
  "prose-only|Verified manually, looks good." \
  "cmd-no-out|\$ bash script/checks-local.sh" \
  "inline-no-out|- \`bash script/checks-local.sh\`"; do
  cname=${case_pair%%|*}
  cbody=${case_pair#*|}
  cat >"$tmp/p3213-verify-bad-${cname}.md" <<EOF
Closes #3213

## Why
Test negative path.

## Verification
$cbody

Builder: agent=claude model=claude-sonnet-5-5
EOF
  run_gate "$tmp/p3213-verify-bad-${cname}.md"
  if [ "$ec" -eq 1 ] && [[ "$out" == *"## Verification"* ]]; then
    ok "#3213: ## Verification ($cname) rejected by pr-body-gate.py naming ## Verification"
  else
    bad "#3213: ## Verification ($cname) in pr-body-gate.py (ec=$ec, out=$out)"
  fi
  run_check_pr "$tmp/p3213-verify-bad-${cname}.md"
  if [ "$ec" -eq 1 ] && [[ "$err" == *"## Verification"* ]]; then
    ok "#3213: ## Verification ($cname) rejected by check-pr-body.sh naming ## Verification"
  else
    bad "#3213: ## Verification ($cname) in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
  fi
done

# (2b) Invalid ## Verification WITH host-local screenshot path is rejected by both pr-body-gate.py and check-pr-body.sh
cat >"$tmp/p3213-verify-shot.md" <<'EOF'
Closes #3213

## Verification
- Checked page at 390x844: /Users/alice/shots/home.png
- `bash script/checks-local.sh` -> all checks passed

Builder: agent=claude model=claude-sonnet-5-5
EOF
run_gate "$tmp/p3213-verify-shot.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"host-local screenshot path"* ]]; then
  ok "#3213: ## Verification with host-local screenshot path rejected by pr-body-gate.py"
else
  bad "#3213: ## Verification host-local screenshot in pr-body-gate.py (ec=$ec, out=$out)"
fi
run_check_pr "$tmp/p3213-verify-shot.md"
if [ "$ec" -eq 1 ] && [[ "$err" == *"host-local screenshot path"* ]]; then
  ok "#3213: ## Verification with host-local screenshot path rejected by check-pr-body.sh"
else
  bad "#3213: ## Verification host-local screenshot in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
fi

# (2c) UI diff with ## Verification enforces real UI check (helper unit tests alone rejected; Playwright/390x844 accepted)
cat >"$tmp/p3213-ui-unit.md" <<'EOF'
Closes #51
Mobile parity: paired #61

## Readers
- CartBanner: covered by web/src/lib/cart.test.ts

## Verification
- `bun test --isolate web/src/lib/cart.test.ts` -> 4 passed, 0 failed

Builder: agent=claude model=claude-sonnet-5-5
EOF
run_gate "$tmp/p3213-ui-unit.md" --diff "$tmp/r18-ui.diff"
if [ "$ec" -eq 1 ] && [[ "$out" == *"helper unit tests alone"* ]]; then
  ok "#3213: UI diff with helper unit tests alone in ## Verification rejected"
else
  bad "#3213: UI diff unit-only ## Verification (ec=$ec, out=$out)"
fi

cat >"$tmp/p3213-ui-ok.md" <<'EOF'
Closes #51
Mobile parity: paired #61

## Readers
- CartBanner: covered by web/e2e/cart.spec.ts

## Verification
- `bunx playwright test web/e2e/cart.spec.ts` -> 1 passed (390x844 viewport verified)

Builder: agent=claude model=claude-sonnet-5-5
EOF
run_gate "$tmp/p3213-ui-ok.md" --diff "$tmp/r18-ui.diff"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "#3213: UI diff with Playwright/390x844 check in ## Verification passes"
else
  bad "#3213: UI diff ok ## Verification (ec=$ec, out=$out, err=$err)"
fi

# (2d) Checked acceptance box (body and linked issue) without proof in ## Verification is rejected; with proof passes
cat >"$tmp/p3213-acc-bad.md" <<'EOF'
Closes #3214

## Acceptance
- [x] Parser rejects malformed lines cleanly.

## Verification
- Parser rejects malformed lines cleanly: looks good to me
- `bash script/checks-local.sh` -> all checks passed

Builder: agent=claude model=claude-sonnet-5-5
EOF
cat >"$tmp/issue-3214.md" <<'EOF'
## Acceptance
- [ ] Parser rejects malformed lines cleanly.
EOF
run_gate "$tmp/p3213-acc-bad.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"Parser rejects malformed"* ]]; then
  ok "#3213: checked acceptance box lacking proof in ## Verification rejected by pr-body-gate.py"
else
  bad "#3213: checked acceptance lacking proof in pr-body-gate.py (ec=$ec, out=$out)"
fi
run_check_pr "$tmp/p3213-acc-bad.md"
if [ "$ec" -eq 1 ]; then
  ok "#3213: linked issue acceptance box lacking proof in ## Verification rejected by check-pr-body.sh"
else
  bad "#3213: linked issue acceptance lacking proof in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
fi

cat >"$tmp/p3213-acc-ok.md" <<'EOF'
Closes #3214

## Acceptance
- [x] Parser rejects malformed lines cleanly.

## Verification
- Parser rejects malformed lines cleanly: `bash script/tests/parser.test.sh` -> 5 passed, 0 failed

Builder: agent=claude model=claude-sonnet-5-5
EOF
run_gate "$tmp/p3213-acc-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "#3213: checked acceptance box with proof in ## Verification passes pr-body-gate.py"
else
  bad "#3213: checked acceptance with proof in pr-body-gate.py (ec=$ec, out=$out, err=$err)"
fi
run_check_pr "$tmp/p3213-acc-ok.md"
if [ "$ec" -eq 0 ]; then
  ok "#3213: linked issue acceptance box with proof in ## Verification passes check-pr-body.sh"
else
  bad "#3213: linked issue acceptance with proof in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
fi
rm -f "$tmp/issue-3214.md"

# (2e) PR body missing BOTH ## Verification and ## Self-check rejected naming ## Verification
cat >"$tmp/p3213-missing-both.md" <<'EOF'
Closes #3213

## Why
Test missing verification section.

Builder: agent=claude model=claude-sonnet-5-5
EOF
run_gate "$tmp/p3213-missing-both.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"## Verification"* ]]; then
  ok "#3213: PR body missing both ## Verification and ## Self-check rejected by pr-body-gate.py naming ## Verification"
else
  bad "#3213: missing both in pr-body-gate.py (ec=$ec, out=$out)"
fi
run_check_pr "$tmp/p3213-missing-both.md"
if [ "$ec" -eq 1 ] && [[ "$err" == *"## Verification"* ]]; then
  ok "#3213: PR body missing both ## Verification and ## Self-check rejected by check-pr-body.sh naming ## Verification"
else
  bad "#3213: missing both in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
fi

# (3) Legacy ## Self-check remains accepted by both pr-body-gate.py and check-pr-body.sh
cat >"$tmp/p3213-legacy-sc.md" <<'EOF'
Closes #3213

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
$ bash script/checks-local.sh
all checks passed
EOF
run_gate "$tmp/p3213-legacy-sc.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "#3213: legacy ## Self-check remains accepted by pr-body-gate.py"
else
  bad "#3213: legacy ## Self-check in pr-body-gate.py (ec=$ec, out=$out, err=$err)"
fi
run_check_pr "$tmp/p3213-legacy-sc.md"
if [ "$ec" -eq 0 ]; then
  ok "#3213: legacy ## Self-check remains accepted by check-pr-body.sh"
else
  bad "#3213: legacy ## Self-check in check-pr-body.sh (ec=$ec, out=$out, err=$err)"
fi

# (3b) Transitional PR body with prose ## Verification + command ## Self-check passes; host-local shot in either fails
cat >"$tmp/p3213-both-ok.md" <<'EOF'
Closes #3213

## Verification
- Passed.

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
$ bash script/checks-local.sh
exit 0
EOF
run_gate "$tmp/p3213-both-ok.md"
if [ "$ec" -eq 0 ] && [ -z "$out" ]; then
  ok "#3213: transitional PR body with prose ## Verification and command ## Self-check passes"
else
  bad "#3213: transitional PR body (ec=$ec, out=$out, err=$err)"
fi

cat >"$tmp/p3213-both-bad-shot.md" <<'EOF'
Closes #3213

## Verification
- `bash script/checks-local.sh` -> exit 0

Builder: agent=claude model=claude-sonnet-5-5

## Self-check
- /tmp/leak-shot.png
EOF
run_gate "$tmp/p3213-both-bad-shot.md"
if [ "$ec" -eq 1 ] && [[ "$out" == *"host-local screenshot path"* ]]; then
  ok "#3213: host-local screenshot path in ## Self-check still rejected when ## Verification is present"
else
  bad "#3213: host-local screenshot in ## Self-check alongside ## Verification (ec=$ec, out=$out)"
fi

# (4) worker-startup.sh Finish block aligns builder PR-body guidance with worker.md and adds Rule 4 for verifiers
ws_fn_out=$(bash -c '
  set -euo pipefail
  tmp_ws=$1
  root_ws=$2
  WORKER_BRIEF_DIR="$tmp_ws"
  die() { echo "$*" >&2; exit 1; }
  role_from_title() {
    case "${1:-}" in
      *\|*) printf "%s\n" "${1#*|}" ;;
      *) return 1 ;;
    esac
  }
  eval "$(sed -n "/^builder_review_line()/,/^with_refs_line()/p" "$root_ws/script/worker-startup.sh" | sed "\$d")"
  eval "$(sed -n "/^is_verifier_start()/,/^}/p" "$root_ws/script/worker-startup.sh")"
  cat >"$tmp_ws/b.md" <<'"'"'EOF'"'"'
Refs #3213
Role: fullstack-dev
EOF
  out_b=$(with_finish_block "$tmp_ws/b.md" run1 claude claude-sonnet-5-5 "#3213|fullstack-dev")
  echo "===BUILDER==="
  cat "$out_b"
  cat >"$tmp_ws/v.md" <<'"'"'EOF'"'"'
Refs #3213
Type: verify
Role: qa-sdet
EOF
  out_v=$(with_finish_block "$tmp_ws/v.md" run1 claude claude-sonnet-5-5 "#3213|qa-sdet")
  echo "===VERIFIER_NOFIN==="
  cat "$out_v"
  cat >"$tmp_ws/v2.md" <<'"'"'EOF'"'"'
Refs #3213
Role: qa-sdet

## Finish
Post verdict.
EOF
  out_v2=$(with_finish_block "$tmp_ws/v2.md" run1 claude claude-sonnet-5-5 "#3213|qa-sdet")
  echo "===VERIFIER_WITHFIN==="
  cat "$out_v2"
' _ "$tmp" "$root" 2>&1) || ws_fn_ec=$?
ws_fn_ec=${ws_fn_ec:-0}
if [ "$ws_fn_ec" -eq 0 ] \
  && [[ "$ws_fn_out" == *"40 lines"* ]] \
  && [[ "$ws_fn_out" == *"Why"* ]] \
  && [[ "$ws_fn_out" == *"What changed"* ]] \
  && [[ "$ws_fn_out" == *"Scope"* ]] \
  && [[ "$ws_fn_out" == *"Tradeoffs"* ]] \
  && [[ "$ws_fn_out" == *"Blast Radius"* ]] \
  && [[ "$ws_fn_out" == *"## Verification"* ]] \
  && [[ "$ws_fn_out" == *"PR comment"* ]] \
  && [[ "$ws_fn_out" != *"## Self-check"* ]]; then
  ok "#3213: worker-startup.sh builder Finish block aligns with worker.md ## Verification guidance"
else
  bad "#3213: worker-startup.sh builder Finish block (ec=$ws_fn_ec, out=$ws_fn_out)"
fi
verifier_nofin=${ws_fn_out#*===VERIFIER_NOFIN===}
verifier_nofin=${verifier_nofin%%===VERIFIER_WITHFIN===*}
verifier_withfin=${ws_fn_out#*===VERIFIER_WITHFIN===}
if [ "$ws_fn_ec" -eq 0 ] \
  && [[ "$verifier_nofin" == *"hold only for regressions at this head or a bug a user would hit; report a pre-existing base failure in one line"* ]] \
  && [[ "$verifier_withfin" == *"hold only for regressions at this head or a bug a user would hit; report a pre-existing base failure in one line"* ]]; then
  ok "#3213: worker-startup.sh verifier Finish block includes worker.md Rule 4 (with and without ## Finish)"
else
  bad "#3213: worker-startup.sh verifier Rule 4 (ec=$ws_fn_ec, out=$ws_fn_out)"
fi

# ---------------------------------------------------------------------------
# #3463: Run check-ux-scar.sh inside check-pr-body.sh before opening a PR
# ---------------------------------------------------------------------------
ux_init_repo() {
  local dir=$1
  mkdir -p "$dir/web/src/components" "$dir/script"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.name "Test"
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config commit.gpgsign false
  printf 'export const CartBanner = () => "v1";\n' >"$dir/web/src/components/CartBanner.tsx"
  printf '#!/usr/bin/env bash\necho ok\n' >"$dir/script/helper.sh"
  git -C "$dir" add -A
  git -C "$dir" commit -q -m "chore: initial commit"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  git -C "$dir" checkout -q -b feat/test
}

cat >"$tmp/p3463-ui-body.md" <<'EOF'
Closes #3463
Mobile parity: paired #3464

## Readers
- CartBanner: covered by web/e2e/cart.spec.ts

## Verification
- `bunx playwright test web/e2e/cart.spec.ts` -> 1 passed (390x844 viewport verified)

Builder: agent=claude model=claude-sonnet-5-5
EOF

cat >"$tmp/p3463-ui-body-exempt.md" <<'EOF'
Closes #3463
Mobile parity: paired #3464
UX-scar: exempt PR body exemption must not bypass commit-body rule

## Readers
- CartBanner: covered by web/e2e/cart.spec.ts

## Verification
- `bunx playwright test web/e2e/cart.spec.ts` -> 1 passed (390x844 viewport verified)

Builder: agent=claude model=claude-sonnet-5-5
EOF

cat >"$tmp/p3463-script-body.md" <<'EOF'
Closes #3463

## Verification
- `bash script/checks-local.sh` -> all checks passed

Builder: agent=claude model=claude-sonnet-5-5
EOF

# (1) fix(ui) branch touching a UI file with no scar test is refused with exit 1 and check-ux-scar message
ux_repo1="$tmp/p3463-fix-ui"
ux_init_repo "$ux_repo1"
printf 'export const CartBanner = () => "v2";\n' >"$ux_repo1/web/src/components/CartBanner.tsx"
git -C "$ux_repo1" add web/src/components/CartBanner.tsx
git -C "$ux_repo1" commit -q -m "fix(ui): fix cart banner alignment"

run_check_pr --repo-dir "$ux_repo1" "$tmp/p3463-ui-body.md"
if [ "$ec" -eq 1 ] && [[ "$err" == *"check-ux-scar"* ]]; then
  ok "#3463: fix(ui) branch changing UI without scar test is refused with check-ux-scar message"
else
  bad "#3463: fix(ui) branch without scar test (ec=$ec, out=$out, err=$err)"
fi

# (5) Negative path: UX-scar: exempt only in PR body does not pass
run_check_pr --repo-dir "$ux_repo1" "$tmp/p3463-ui-body-exempt.md"
if [ "$ec" -eq 1 ] && [[ "$err" == *"check-ux-scar"* ]]; then
  ok "#3463: UX-scar: exempt only in PR body does not bypass the check"
else
  bad "#3463: UX-scar: exempt only in PR body (ec=$ec, out=$out, err=$err)"
fi

# (4b) --title wins over commit subject (fix commit overridden by feat --title passes)
run_check_pr --repo-dir "$ux_repo1" --title "feat(ui): update cart banner (#3463)" "$tmp/p3463-ui-body.md"
if [ "$ec" -eq 0 ]; then
  ok "#3463: --title feat(ui) overrides fix(ui) commit subject and passes"
else
  bad "#3463: --title feat overrides fix commit (ec=$ec, out=$out, err=$err)"
fi

# (2a) Same branch passes once a commit body has UX-scar: exempt <reason>
ux_repo2a="$tmp/p3463-fix-ui-exempt"
cp -R "$ux_repo1" "$ux_repo2a"
git -C "$ux_repo2a" commit --allow-empty -q -m "chore: document exemption" -m "UX-scar: exempt visual copy alignment verified manually"
run_check_pr --repo-dir "$ux_repo2a" "$tmp/p3463-ui-body.md"
if [ "$ec" -eq 0 ]; then
  ok "#3463: fix(ui) branch passes with UX-scar: exempt in commit body"
else
  bad "#3463: fix(ui) branch with commit UX-scar: exempt (ec=$ec, out=$out, err=$err)"
fi

# (2b) Same branch passes once it adds a qualifying scar test
ux_repo2b="$tmp/p3463-fix-ui-scar"
cp -R "$ux_repo1" "$ux_repo2b"
mkdir -p "$ux_repo2b/web/e2e/regression/ux-invariants"
printf 'test("cart banner", () => {});\n' >"$ux_repo2b/web/e2e/regression/ux-invariants/ux-3463-cart-banner.spec.ts"
git -C "$ux_repo2b" add web/e2e/regression/ux-invariants/ux-3463-cart-banner.spec.ts
git -C "$ux_repo2b" commit -q -m "test(e2e): add cart banner UX scar test"
run_check_pr --repo-dir "$ux_repo2b" "$tmp/p3463-ui-body.md"
if [ "$ec" -eq 0 ]; then
  ok "#3463: fix(ui) branch passes after adding a qualifying scar test"
else
  bad "#3463: fix(ui) branch with qualifying scar test (ec=$ec, out=$out, err=$err)"
fi

# (3) feat branch whose second commit subject starts with fix: is not refused when --title is absent
ux_repo3="$tmp/p3463-feat-then-fix"
ux_init_repo "$ux_repo3"
printf 'export const CartBanner = () => "v2";\n' >"$ux_repo3/web/src/components/CartBanner.tsx"
git -C "$ux_repo3" add web/src/components/CartBanner.tsx
git -C "$ux_repo3" commit -q -m "feat(ui): add cart banner"
printf 'export const CartBanner = () => "v3";\n' >"$ux_repo3/web/src/components/CartBanner.tsx"
git -C "$ux_repo3" add web/src/components/CartBanner.tsx
git -C "$ux_repo3" commit -q -m "fix(ui): tweak banner padding"
run_check_pr --repo-dir "$ux_repo3" "$tmp/p3463-ui-body.md"
if [ "$ec" -eq 0 ]; then
  ok "#3463: feat branch with second fix: commit passes when --title is absent"
else
  bad "#3463: feat branch with second fix: commit (ec=$ec, out=$out, err=$err)"
fi

# (4a) --title wins over commit subject (feat commit overridden by fix --title is refused)
run_check_pr --repo-dir "$ux_repo3" --title "fix(ui): repair cart banner (#3463)" "$tmp/p3463-ui-body.md"
if [ "$ec" -eq 1 ] && [[ "$err" == *"check-ux-scar"* ]]; then
  ok "#3463: --title fix(ui) overrides feat(ui) commit subject and refuses"
else
  bad "#3463: --title fix overrides feat commit (ec=$ec, out=$out, err=$err)"
fi

# (6) Negative path: when check-ux-scar.sh cannot read the diff and exits nonzero, check-pr-body.sh refuses
ux_failbin="$tmp/p3463-failbin"
mkdir -p "$ux_failbin"
real_git=$(command -v git)
cat >"$ux_failbin/git" <<EOS
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "--no-renames" ]; then
    echo "fatal: simulated git diff read error" >&2
    exit 128
  fi
done
exec "$real_git" "\$@"
EOS
chmod +x "$ux_failbin/git"
out=$(cd "$tmp" && PATH="$ux_failbin:$PATH" bash "$check_pr" --repo-dir "$ux_repo1" --diff "$tmp/r18-ui.diff" "$tmp/p3463-ui-body.md" 2>"$tmp/cpr.err"); ec=$?
err=$(cat "$tmp/cpr.err")
if [ "$ec" -eq 1 ] && [[ "$err" == *"check-ux-scar"* ]]; then
  ok "#3463: check-pr-body.sh refuses when check-ux-scar.sh cannot read the diff"
else
  bad "#3463: check-ux-scar diff read failure (ec=$ec, out=$out, err=$err)"
fi

# (7) Non-UI branch, repo without merge base, and run outside a git checkout behave as before
ux_repo7a="$tmp/p3463-non-ui"
ux_init_repo "$ux_repo7a"
printf '#!/usr/bin/env bash\necho updated\n' >"$ux_repo7a/script/helper.sh"
git -C "$ux_repo7a" add script/helper.sh
git -C "$ux_repo7a" commit -q -m "fix(script): update helper"
run_check_pr --repo-dir "$ux_repo7a" "$tmp/p3463-script-body.md"
if [ "$ec" -eq 0 ]; then
  ok "#3463: branch with no UI change passes as before"
else
  bad "#3463: non-UI branch (ec=$ec, out=$out, err=$err)"
fi

ux_repo7b="$tmp/p3463-no-base"
mkdir -p "$ux_repo7b/web/src/components"
git -C "$ux_repo7b" init -q -b main
git -C "$ux_repo7b" config user.name "Test"
git -C "$ux_repo7b" config user.email "test@example.com"
git -C "$ux_repo7b" config commit.gpgsign false
printf 'export const CartBanner = () => "v1";\n' >"$ux_repo7b/web/src/components/CartBanner.tsx"
git -C "$ux_repo7b" add -A
git -C "$ux_repo7b" commit -q -m "fix(ui): local-only commit with no origin merge base"
run_check_pr --repo-dir "$ux_repo7b" "$tmp/p3463-ui-body.md"
if [ "$ec" -eq 0 ]; then
  ok "#3463: git checkout without merge base skips UX scar check and passes"
else
  bad "#3463: git checkout without merge base (ec=$ec, out=$out, err=$err)"
fi

ux_nongit="$tmp/p3463-not-a-git-repo"
mkdir -p "$ux_nongit"
run_check_pr --repo-dir "$ux_nongit" "$tmp/p3463-script-body.md"
if [ "$ec" -eq 0 ]; then
  ok "#3463: run outside a git checkout skips UX scar check and passes"
else
  bad "#3463: run outside a git checkout (ec=$ec, out=$out, err=$err)"
fi

echo "no-prose-brief-pr-gates: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
