#!/usr/bin/env bash
# Tests for templates/agent-team/bin/pre-pr-check.sh. Run: bash templates/agent-team/bin/pre-pr-check.test.sh
# Sets up a temporary git repo for each scenario so the script exercises real git commands.
# The script is copied into each temp repo's bin/ so REPO_ROOT resolves to that repo.
set -u
SCRIPT_SRC="$(cd "$(dirname "$0")" && pwd)/pre-pr-check.sh"
fail=0
pass() { echo "ok   $1"; }
bad()  { echo "FAIL $1"; fail=1; }

new_repo() {
	local d
	d="$(mktemp -d)"
	git -C "$d" init -q
	git -C "$d" config user.email "test@example.com"
	git -C "$d" config user.name  "Test"
	git -C "$d" remote add origin https://example.com/repo.git
	mkdir -p "$d/docs" "$d/bin"
	cp "$SCRIPT_SRC" "$d/bin/pre-pr-check.sh"
	chmod +x "$d/bin/pre-pr-check.sh"
	printf '# readme\n' > "$d/README.md"
	git -C "$d" add .
	git -C "$d" commit -qm "initial"
	git -C "$d" branch -M main 2>/dev/null || true
	git -C "$d" update-ref refs/remotes/origin/main HEAD
	echo "$d"
}

run_check() {
	local d="$1"; shift
	bash "$d/bin/pre-pr-check.sh" --base origin/main "$@" 2>&1
}

# 1. No changed files after initial commit: exits 0 with "no changed files" message
d="$(new_repo)"
out="$(run_check "$d")"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "no changed files" \
	&& pass "no changed files exits 0" || bad "no changed files exits 0: rc=$rc out=$out"
rm -rf "$d"

# 2. A changed markdown file is detected: script exits 0 with PASSED
d="$(new_repo)"
printf '# changed\n' > "$d/docs/guide.md"
git -C "$d" add docs/guide.md
git -C "$d" commit -qm "add guide"
out="$(run_check "$d")"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "PASSED" \
	&& pass "docs change passes" || bad "docs change passes: rc=$rc out=$out"
rm -rf "$d"

# 3. check-doc-links.sh failure bubbles up as a gate failure
d="$(new_repo)"
printf '#!/usr/bin/env bash\nexit 1\n' > "$d/bin/check-doc-links.sh"
chmod +x "$d/bin/check-doc-links.sh"
printf '# changed\n' > "$d/docs/guide.md"
git -C "$d" add .
git -C "$d" commit -qm "add guide"
out="$(run_check "$d")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "FAILED" \
	&& pass "doc-links failure exits non-zero" || bad "doc-links failure exits non-zero: rc=$rc out=$out"
rm -rf "$d"

# 4. project_extra_checks hook: failure stops the gate (via hooks file)
d="$(new_repo)"
printf '# new\n' > "$d/file.md"
git -C "$d" add file.md
git -C "$d" commit -qm "add file"
# create a hooks file that overrides project_extra_checks to fail
printf 'project_extra_checks() { echo "extra-fail" >&2; return 1; }\n' \
	> "$d/bin/pre-pr-check-hooks.sh"
out="$(run_check "$d")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "extra-fail" \
	&& pass "extra_checks hook failure exits non-zero" || bad "extra_checks hook failure: rc=$rc out=$out"
rm -rf "$d"

# 5. Untracked file is included in CHANGED count
d="$(new_repo)"
printf 'hello\n' > "$d/untracked.txt"
out="$(run_check "$d")"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "PASSED" \
	&& pass "untracked file counted" || bad "untracked file counted: rc=$rc out=$out"
rm -rf "$d"

# 6. Web app at repo root: project_web_root returning REPO_ROOT lints all changed web files
d="$(new_repo)"
mkdir -p "$d/src"
printf 'export function foo() {}\n' > "$d/src/app.tsx"
git -C "$d" add src/app.tsx
git -C "$d" commit -qm "add tsx"
cat > "$d/bin/pre-pr-check-hooks.sh" << 'EOF'
project_web_root() { echo "${REPO_ROOT}"; }
project_web_js_check() { echo "web-check: $#" >&2; return 0; }
EOF
out="$(run_check "$d" 2>&1)"; rc=$?
[ "$rc" -eq 0 ] && echo "$out" | grep -q "web-check" \
	&& pass "web app at repo root runs web check" || bad "web app at repo root runs web check: rc=$rc out=$out"
rm -rf "$d"

# 7. Missing --base ref: exits non-zero with an error message
d="$(new_repo)"
out="$(bash "$d/bin/pre-pr-check.sh" --base origin/nonexistent 2>&1)"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "cannot diff" \
	&& pass "missing --base ref exits non-zero" || bad "missing --base ref exits non-zero: rc=$rc out=$out"
rm -rf "$d"

# 8. Multi-command hook: first command failure exits non-zero even if second would pass
d="$(new_repo)"
printf '# new\n' > "$d/file.md"
git -C "$d" add file.md
git -C "$d" commit -qm "add file"
cat > "$d/bin/pre-pr-check-hooks.sh" << 'EOF'
project_extra_checks() {
    echo "cmd1" >&2
    false
    echo "cmd2" >&2
    return 0
}
EOF
out="$(run_check "$d")"; rc=$?
[ "$rc" -ne 0 ] && echo "$out" | grep -q "cmd1" \
	&& pass "multi-cmd hook: first command failure exits non-zero" \
	|| bad "multi-cmd hook: first command failure exits non-zero: rc=$rc out=$out"
rm -rf "$d"

# 9-14. PR body: the shared gate and the repo's own check both run, and either one fails the script (#3016).
dotfiles_root="$(cd "$(dirname "$0")/../../.." && pwd)"
body_repo() {
	local d
	d="$(new_repo)"
	printf 'x\n' > "$d/file.txt"
	# The repo's own rule: a line the shared gate knows nothing about.
	printf '#!/usr/bin/env bash\ngrep -q "^Extra:" "$1" || { echo "body needs an Extra: line"; exit 1; }\n' > "$d/bin/check-pr-body.sh"
	git -C "$d" add . && git -C "$d" commit -qm "add file"
	echo "$d"
}
good_body='## Self-check
$ bash x.test.sh
ok 3 passed

Builder: agent=grok model=grok-4.7-high
Extra: yes'
# body_case <label> <want rc: 0|1> <text the output must hold> <body> [dotfiles root]
body_case() {
	local d
	d="$(body_repo)"
	printf '%s\n' "$4" > "$d/.git/body.md"
	out="$(DOTFILES="${5:-$dotfiles_root}" run_check "$d" --pr-body "$d/.git/body.md")"; rc=$?
	[ "$rc" -eq "$2" ] && grep -qF -- "$3" <<<"$out" && pass "$1" || bad "$1: rc=$rc out=$out"
	rm -rf "$d"
}
body_case "a body both checks accept passes" 0 "PASSED" "$good_body"
body_case "a body only the repo check rejects fails" 1 "body needs an Extra: line" "$(grep -v '^Extra:' <<<"$good_body")"
body_case "a body only the shared gate rejects fails" 1 "PR body needs a 'Builder:" "$(grep -v '^Builder:' <<<"$good_body")"
body_case "a missing shared gate fails" 1 "shared PR body gate not found" "$good_body" /nonexistent

d="$(body_repo)"
out="$(run_check "$d" --pr-body "$d/none.md")"; rc=$?
[ "$rc" -ne 0 ] && grep -q "no PR body file" <<<"$out" \
	&& pass "a missing body file fails" || bad "a missing body file fails: rc=$rc out=$out"
out="$(run_check "$d")"; rc=$?
[ "$rc" -eq 0 ] && grep -q "PR body NOT checked" <<<"$out" \
	&& pass "no --pr-body says the body was not checked" || bad "no --pr-body reminder: rc=$rc out=$out"
rm -rf "$d"

echo
if [ "$fail" -eq 0 ]; then
	echo "All tests passed."
else
	echo "Some tests FAILED." >&2
	exit 1
fi
