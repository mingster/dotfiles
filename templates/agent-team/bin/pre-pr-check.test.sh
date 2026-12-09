#!/usr/bin/env bash
# Tests for bin/pre-pr-check.sh.example. Run: bash bin/pre-pr-check.test.sh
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

echo
if [ "$fail" -eq 0 ]; then
	echo "All tests passed."
else
	echo "Some tests FAILED." >&2
	exit 1
fi
