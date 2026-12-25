#!/usr/bin/env bash
# Fast local pre-PR gate: runs on changed files vs origin/main (or --base <ref>).
# Includes uncommitted (staged/unstaged) and untracked changes. Exits non-zero on first failure.
# Copy to bin/pre-pr-check.sh in your project and implement the hook functions below.
# Usage: pre-pr-check.sh [--base <ref>] [--pr-body <file>]
# Run it with --pr-body before `gh pr create`: the body must pass the shared gate (check-pr-body.sh in
# ${DOTFILES:-~/dotfiles}/script, which runs pr-body-gate.py) and this repo's bin/check-pr-body.sh when it has one.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BASE="origin/main"
PR_BODY=""

while [[ $# -gt 0 ]]; do
	case "$1" in
		--base)
			[[ $# -ge 2 ]] || { echo "pre-pr-check: --base requires a value" >&2; exit 1; }
			BASE="$2"; shift 2 ;;
		--pr-body)
			[[ $# -ge 2 ]] || { echo "pre-pr-check: --pr-body requires a value" >&2; exit 1; }
			[[ -f "$2" ]] || { echo "pre-pr-check: no PR body file at '$2'" >&2; exit 1; }
			PR_BODY="$2"; shift 2 ;;
		*) echo "Unknown option: $1" >&2; exit 1 ;;
	esac
done

# ---------------------------------------------------------------------------
# Hook: project_web_root
# Return the absolute path to the directory where your web linter runs.
# Default: none (web lint step is skipped when this returns empty).
# ---------------------------------------------------------------------------
project_web_root() { echo ""; }

# ---------------------------------------------------------------------------
# Hook: project_web_js_check <web_root> <file>...
# Run biome on all passed files; run eslint only on JS/TS files.
# Called when project_web_root is non-empty and web files changed.
# Return non-zero to fail the gate.
# ---------------------------------------------------------------------------
project_web_js_check() {
	local web_root="$1"; shift
	local files=("$@")
	if ! (cd "${web_root}" && bunx --no-install biome check --no-errors-on-unmatched -- "${files[@]}"); then
		echo "FAIL: biome check" >&2; return 1
	fi
	local js_files=()
	for f in "${files[@]}"; do
		case "$f" in *.ts|*.tsx|*.js|*.jsx) js_files+=("$f") ;; esac
	done
	if [[ ${#js_files[@]} -gt 0 ]]; then
		if ! (cd "${web_root}" && bunx --no-install eslint -- "${js_files[@]}"); then
			echo "FAIL: eslint" >&2; return 1
		fi
	fi
}

# ---------------------------------------------------------------------------
# Hook: project_extra_checks
# Run any project-specific checks that do not fit the patterns above.
# Return non-zero to fail the gate.
# ---------------------------------------------------------------------------
project_extra_checks() { return 0; }

# Optional: source a hooks file from the same directory to override the functions above
# without editing this script. Create bin/pre-pr-check-hooks.sh in your project.
_hooks_file="${SCRIPT_DIR}/pre-pr-check-hooks.sh"
# shellcheck source=/dev/null
[[ -f "${_hooks_file}" ]] && . "${_hooks_file}"
unset _hooks_file

# Export hook functions so bash -c subshells inherit the (possibly overridden) versions
# and set -euo pipefail inside the subshell applies within the function body.
export -f project_web_js_check project_extra_checks

# ---------------------------------------------------------------------------
# Collect changed files: branch diff + working-tree changes + untracked, deduped.
# Branch diff fails fast on an invalid or missing --base ref.
# Branch diff includes deleted files so doc-links and hooks still run on delete-only branches.
# ---------------------------------------------------------------------------
_branch_diff=""
_branch_diff="$(git -C "${REPO_ROOT}" diff --name-only "${BASE}...HEAD")" || {
	echo "pre-pr-check: cannot diff against '${BASE}' (invalid ref or git error)" >&2
	exit 1
}

CHANGED=()
while IFS= read -r line; do
	[[ -n "$line" ]] && CHANGED+=("$line")
done < <(
	{
		printf '%s\n' "${_branch_diff}"
		git -C "${REPO_ROOT}" diff --name-only --diff-filter=d HEAD 2>/dev/null || true
		git -C "${REPO_ROOT}" ls-files --others --exclude-standard 2>/dev/null || true
	} | sort -u
)
unset _branch_diff

if [[ ${#CHANGED[@]} -eq 0 ]]; then
	echo "pre-pr-check: no changed files detected vs ${BASE}"
	exit 0
fi

PASS=true
WEB_ROOT=""
WEB_ROOT="$(project_web_root)"
WEB_ROOT="${WEB_ROOT%/}"  # strip trailing slash
WEB_FILES=()
DOCS_CHANGED=false
WEB_CHANGED=false

for f in "${CHANGED[@]}"; do
	case "$f" in
		*.md|docs/*|changelog.d/*) DOCS_CHANGED=true ;;
	esac

	if [[ -n "${WEB_ROOT}" ]]; then
		if [[ "${WEB_ROOT}" == "${REPO_ROOT}" ]]; then
			# web app is at repo root; every changed file is a web file
			WEB_CHANGED=true
			if [[ -f "${REPO_ROOT}/${f}" ]]; then
				WEB_FILES+=("$f")
			fi
		else
			rel_prefix="${WEB_ROOT#"${REPO_ROOT}/"}"
			case "$f" in
				"${rel_prefix}/"*)
					WEB_CHANGED=true
					rel="${f#"${rel_prefix}/"}"
					if [[ -f "${REPO_ROOT}/${f}" ]]; then
						WEB_FILES+=("$rel")
					fi
					;;
			esac
		fi
	fi
done

# -- 1. Lint on changed web files (biome on all; eslint on JS/TS only via hook)
if [[ "${WEB_CHANGED}" == true ]] && [[ ${#WEB_FILES[@]} -gt 0 ]]; then
	echo "==> biome + eslint on ${#WEB_FILES[@]} changed web file(s)..."
	if ! bash -c 'set -euo pipefail; project_web_js_check "$@"' bash "${WEB_ROOT}" "${WEB_FILES[@]}"; then
		PASS=false
	fi
fi

[[ "${PASS}" == true ]] || { echo; echo "pre-pr-check FAILED (biome/eslint)"; exit 1; }

# -- 2. Doc links when docs/md/changelog changed
if [[ "${DOCS_CHANGED}" == true ]]; then
	echo "==> check-doc-links..."
	if [[ -f "${REPO_ROOT}/bin/check-doc-links.sh" ]]; then
		if ! (cd "${REPO_ROOT}" && bash bin/check-doc-links.sh 2>&1); then
			echo "FAIL: check-doc-links" >&2; PASS=false
		fi
	fi
fi

[[ "${PASS}" == true ]] || { echo; echo "pre-pr-check FAILED (doc-links)"; exit 1; }

# -- 3. Project extension hook
echo "==> project extra checks..."
if ! bash -c 'set -euo pipefail; project_extra_checks'; then
	echo "FAIL: project_extra_checks" >&2; PASS=false
fi

[[ "${PASS}" == true ]] || { echo; echo "pre-pr-check FAILED (extra checks)"; exit 1; }

# -- 4. PR body rules: the shared gate, then the repo's own check. Both run, so one pass shows every problem.
if [[ -n "${PR_BODY}" ]]; then
	echo "==> shared PR body gate..."
	shared_gate="${DOTFILES:-${HOME}/dotfiles}/script/check-pr-body.sh"
	if [[ ! -f "${shared_gate}" ]]; then
		echo "FAIL: shared PR body gate not found at ${shared_gate}" >&2; PASS=false
	elif ! bash "${shared_gate}" --repo-dir "${REPO_ROOT}" "${PR_BODY}" 2>&1; then
		echo "FAIL: shared PR body gate" >&2; PASS=false
	fi
	echo "==> bin/check-pr-body.sh..."
	if [[ -f "${REPO_ROOT}/bin/check-pr-body.sh" ]]; then
		if ! bash "${REPO_ROOT}/bin/check-pr-body.sh" "${PR_BODY}" 2>&1; then
			echo "FAIL: check-pr-body" >&2; PASS=false
		fi
	else
		echo "pre-pr-check: this repo has no bin/check-pr-body.sh, only the shared gate applies"
	fi
fi

[[ "${PASS}" == true ]] || { echo; echo "pre-pr-check FAILED (pr-body)"; exit 1; }

echo
echo "pre-pr-check PASSED on ${#CHANGED[@]} changed file(s) vs ${BASE}"
if [[ -z "${PR_BODY}" ]]; then
	echo "PR body NOT checked: run again with --pr-body <file> before gh pr create"
fi
