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
  if [ "$ec" -eq 1 ]; then
    ok "R16(4): refuses '$ph'"
  else
    bad "R16(4): should refuse '$ph' (ec=$ec, out=$out)"
  fi
done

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

echo "no-prose-brief-pr-gates: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
