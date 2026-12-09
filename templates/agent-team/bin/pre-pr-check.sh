#!/usr/bin/env bash
# Fast local pre-PR gate: runs on changed files vs origin/main (or --base <ref>).
# Includes uncommitted (staged/unstaged) and untracked changes. Exits non-zero on first failure.
# Copy to bin/pre-pr-check.sh in your project and implement the hook functions below.
# Usage: pre-pr-check.sh [--base <ref>] [--pr-body <file>]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BASE="origin/main"
PR_BODY=""

while [[ $# -gt 0 ]]; do
	case "$1" in
		--base)   BASE="$2";    shift 2 ;;
		--pr-body) PR_BODY="$2"; shift 2 ;;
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
# Hook: project_web_js_check <web_root> <js_file>...
# Run biome + eslint on the given JS/TS files (paths relative to web root).
# Called only when project_web_root is non-empty and JS/TS files changed.
# Return non-zero to fail the gate.
# ---------------------------------------------------------------------------
project_web_js_check() {
	local web_root="$1"; shift
	local js_files=("$@")
	if ! (cd "${web_root}" && bunx --no-install biome check --no-errors-on-unmatched -- "${js_files[@]}"); then
		echo "FAIL: biome check" >&2; return 1
	fi
	if ! (cd "${web_root}" && bunx --no-install eslint -- "${js_files[@]}"); then
		echo "FAIL: eslint" >&2; return 1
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

# ---------------------------------------------------------------------------
# Collect changed files: branch diff + working-tree changes + untracked, deduped.
# ---------------------------------------------------------------------------
CHANGED=()
while IFS= read -r line; do
	[[ -n "$line" ]] && CHANGED+=("$line")
done < <(
	{
		git -C "${REPO_ROOT}" diff --name-only --diff-filter=d "${BASE}...HEAD" 2>/dev/null || true
		git -C "${REPO_ROOT}" diff --name-only --diff-filter=d HEAD 2>/dev/null || true
		git -C "${REPO_ROOT}" ls-files --others --exclude-standard 2>/dev/null || true
	} | sort -u
)

if [[ ${#CHANGED[@]} -eq 0 ]]; then
	echo "pre-pr-check: no changed files detected vs ${BASE}"
	exit 0
fi

PASS=true
WEB_ROOT=""
WEB_ROOT="$(project_web_root)"
WEB_FILES=()
JS_FILES=()
DOCS_CHANGED=false
WEB_CHANGED=false

for f in "${CHANGED[@]}"; do
	case "$f" in
		*.md|docs/*|changelog.d/*) DOCS_CHANGED=true ;;
	esac

	if [[ -n "${WEB_ROOT}" ]]; then
		rel_prefix="${WEB_ROOT#"${REPO_ROOT}/"}"
		case "$f" in
			"${rel_prefix}/"*)
				WEB_CHANGED=true
				rel="${f#"${rel_prefix}/"}"
				if [[ -f "${REPO_ROOT}/${f}" ]]; then
					WEB_FILES+=("$rel")
					case "$rel" in
						*.ts|*.tsx|*.js|*.jsx) JS_FILES+=("$rel") ;;
					esac
				fi
				;;
		esac
	fi
done

# -- 1. Lint on changed web JS/TS files
if [[ "${WEB_CHANGED}" == true ]] && [[ ${#JS_FILES[@]} -gt 0 ]]; then
	echo "==> biome + eslint on ${#JS_FILES[@]} changed file(s)..."
	if ! project_web_js_check "${WEB_ROOT}" "${JS_FILES[@]}"; then
		PASS=false
	fi
elif [[ "${WEB_CHANGED}" == true ]] && [[ ${#WEB_FILES[@]} -gt 0 ]] && [[ -n "${WEB_ROOT}" ]]; then
	echo "==> biome on ${#WEB_FILES[@]} non-JS web file(s)..."
	if ! (cd "${WEB_ROOT}" && bunx --no-install biome check --no-errors-on-unmatched -- "${WEB_FILES[@]}"); then
		echo "FAIL: biome check" >&2; PASS=false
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
if ! project_extra_checks; then
	echo "FAIL: project_extra_checks" >&2; PASS=false
fi

[[ "${PASS}" == true ]] || { echo; echo "pre-pr-check FAILED (extra checks)"; exit 1; }

# -- 4. PR body rules (optional)
if [[ -n "${PR_BODY}" ]]; then
	echo "==> check-pr-body..."
	if [[ -f "${REPO_ROOT}/bin/check-pr-body.sh" ]]; then
		if ! bash "${REPO_ROOT}/bin/check-pr-body.sh" "${PR_BODY}" 2>&1; then
			echo "FAIL: check-pr-body" >&2; PASS=false
		fi
	fi
fi

[[ "${PASS}" == true ]] || { echo; echo "pre-pr-check FAILED (pr-body)"; exit 1; }

echo
echo "pre-pr-check PASSED on ${#CHANGED[@]} changed file(s) vs ${BASE}"
