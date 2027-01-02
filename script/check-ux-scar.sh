#!/usr/bin/env bash
# R22: For UI/UX bugfix diffs, require an invariant/regression test and reject unnumbered sequential filenames.
# Usage: check-ux-scar.sh [--repo <dir>] [--base <ref>] [--head <ref>] [--title <text>] [--body-file <file>] [--bugfix] [<path>...]
#   -h, --help  print this Usage block
set -euo pipefail

print_usage() { sed -n '/^# Usage:/,/^[^#]/{/^#/s/^# \{0,1\}//p;}' "${BASH_SOURCE[0]}"; }
die() { echo "check-ux-scar: $*" >&2; exit "${2:-1}"; }

repo="." base="${HEAD_CHECK_BASE:-}" head="${HEAD_CHECK_SHA:-HEAD}" title="" body_file="" force_bugfix=0
paths=()
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) print_usage; exit 0 ;;
    --repo) [ $# -ge 2 ] || die "--repo needs a value" 2; repo=$2; shift 2 ;;
    --base) [ $# -ge 2 ] || die "--base needs a value" 2; base=$2; shift 2 ;;
    --head) [ $# -ge 2 ] || die "--head needs a value" 2; head=$2; shift 2 ;;
    --title) [ $# -ge 2 ] || die "--title needs a value" 2; title=$2; shift 2 ;;
    --body-file) [ $# -ge 2 ] || die "--body-file needs a value" 2; body_file=$2; shift 2 ;;
    --bugfix) force_bugfix=1; shift ;;
    --) shift; while [ $# -gt 0 ]; do paths+=("$1"); shift; done ;;
    -*) die "unknown option: $1" 2 ;;
    *) paths+=("$1"); shift ;;
  esac
done

[ -z "$body_file" ] || [ -f "$body_file" ] || die "--body-file not found: $body_file" 2

python3 - "$repo" "$base" "$head" "$title" "$body_file" "$force_bugfix" "${paths[@]+"${paths[@]}"}" <<'PY'
import os
import re
import subprocess
import sys

repo, base, head, title, body_file, force_bugfix_s = sys.argv[1:7]
explicit_paths = sys.argv[7:]
force_bugfix = force_bugfix_s == "1"


def git_lines(*args):
    proc = subprocess.run(
        ["git", "-C", repo, *args],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    return [line for line in proc.stdout.splitlines() if line]


if explicit_paths:
    changed = list(explicit_paths)
    added = list(explicit_paths)
    added_or_modified = list(explicit_paths)
else:
    if base:
        changed = git_lines("diff", "--no-renames", "--name-only", f"{base}...{head}")
        added = git_lines("diff", "--no-renames", "--name-only", "--diff-filter=A", f"{base}...{head}")
        added_or_modified = git_lines("diff", "--no-renames", "--name-only", "--diff-filter=AM", f"{base}...{head}")
    else:
        changed = git_lines("diff", "--no-renames", "--name-only", head)
        added = git_lines("diff", "--no-renames", "--name-only", "--diff-filter=A", head)
        added_or_modified = git_lines("diff", "--no-renames", "--name-only", "--diff-filter=AM", head)
    if changed is None or added is None or added_or_modified is None:
        print("check-ux-scar: cannot determine changed files from git", file=sys.stderr)
        sys.exit(2)

# 1. Filename convention check for added ux-invariants test files (always enforced).
WEB_SCAR_RE = re.compile(r"^ux-[1-9][0-9]*-[a-z0-9][a-z0-9-]*\.(spec|test)\.(ts|tsx|js|jsx)$")
BAD_NATIVE_SEQ_RE = re.compile(r"^(?:0+[0-9]+|[0-9]+[-_]|(?:test|case|step|ux)[-_]?0+[0-9]+)", re.I)

bad_names = []
for path in added:
    norm = path.replace("\\", "/")
    parts = norm.split("/")
    if "ux-invariants" not in parts[:-1]:
        continue
    base_name = parts[-1]
    low = base_name.lower()
    if low.endswith((".ts", ".tsx", ".js", ".jsx")):
        if not WEB_SCAR_RE.match(base_name):
            bad_names.append(
                f"{path} (use issue-numbered ux-<issue>-<slug>.spec.ts; unnumbered or sequential filenames are forbidden)"
            )
    elif low.endswith((".swift", ".kt")):
        if BAD_NATIVE_SEQ_RE.match(base_name):
            bad_names.append(
                f"{path} (avoid sequential numeric prefixes; name the file after the issue and screen)"
            )

if bad_names:
    for item in bad_names:
        print(f"check-ux-scar: FAIL: invalid ux-invariants filename: {item}", file=sys.stderr)
    sys.exit(1)

# 2. Identify non-test UI changes and qualifying invariant/regression tests.
TEST_RE = re.compile(
    r"(\.(test|spec)\.(ts|tsx|js|jsx|mjs|cjs)$)|(^test_[^/]*\.py$)|"
    r"((?:^|/)(?:__tests__|tests?|e2e|UITests|androidTest)/)|"
    r"(Tests?\.swift$)|(Test\.kt$)"
)
WEB_UI_EXTS = (".tsx", ".jsx", ".vue", ".svelte", ".css", ".scss", ".sass", ".less", ".html", ".blade.php")
WEB_UI_DIRS = {"components", "pages", "views", "ui", "styles", "locales", "lang"}
SWIFT_UI_DIRS = {"ui", "view", "views", "screen", "screens", "component", "components"}
ANDROID_UI_DIRS = {"ui", "screen", "screens", "components", "compose"}
ANDROID_UI_SUFFIXES = ("Screen.kt", "View.kt", "Dialog.kt", "Sheet.kt")


def is_test_path(path: str) -> bool:
    return bool(TEST_RE.search(path))


def is_ui_code(path: str) -> bool:
    if is_test_path(path):
        return False
    low = path.lower()
    parts = low.split("/")
    if low.endswith(WEB_UI_EXTS) or any(p in WEB_UI_DIRS for p in parts[:-1]):
        return True
    if low.endswith(".swift"):
        base_name = path.replace("\\", "/").split("/")[-1]
        if any(p in SWIFT_UI_DIRS for p in parts[:-1]) or re.search(r"Screen|Component|View", base_name):
            return True
        return False
    if path.endswith(".kt"):
        if any(p in ANDROID_UI_DIRS for p in parts[:-1]) or path.endswith(ANDROID_UI_SUFFIXES):
            return True
    return False


def is_ux_scar_test(path: str) -> bool:
    norm = path.replace("\\", "/")
    parts = norm.split("/")
    if "ux-invariants" in parts[:-1] and re.search(r"\.(spec|test)\.(ts|tsx|js|jsx)$", norm):
        return True
    if re.search(r"(^|/)e2e/regression/.*\.(spec|test)\.(ts|tsx|js|jsx)$", norm):
        return True
    if norm.endswith(".swift") and (
        "UITests" in parts[:-1]
        or "UxInvariants" in parts[:-1]
        or re.search(r"(UITests|UxInvariant|Accessibility).*\.swift$", parts[-1])
    ):
        return True
    if norm.endswith(".kt") and (
        "androidTest" in parts[:-1]
        or re.search(r"(UiTest|UxInvariant|ComposeTest).*\.kt$", parts[-1])
    ):
        return True
    return False


ui_files = [p for p in changed if is_ui_code(p)]
if not ui_files:
    print("check-ux-scar: ok (no UI code changed)")
    sys.exit(0)

# Determine whether this diff is a UI/UX bugfix.
BUGFIX_RE = re.compile(
    r"^(?:fix|bugfix|hotfix)(?:\([^)]*\))?!?[: ]|\b(?:bug ?fix|ui/ux fix|ux defect|muggle finding)\b",
    re.I,
)

commit_subjects = []
commit_bodies = ""
if base:
    subjects = git_lines("log", "--format=%s", f"{base}..{head}")
    if subjects:
        commit_subjects = subjects
    raw_bodies = git_lines("log", "--format=%B", f"{base}..{head}")
    if raw_bodies:
        commit_bodies = "\n".join(raw_bodies)

is_bugfix = force_bugfix
if not is_bugfix and title:
    is_bugfix = bool(BUGFIX_RE.search(title))
elif not is_bugfix:
    is_bugfix = any(BUGFIX_RE.search(s) for s in commit_subjects)

if not is_bugfix:
    print("check-ux-scar: ok (not a UI/UX bugfix diff)")
    sys.exit(0)

body_text = ""
if body_file:
    with open(body_file, encoding="utf-8", errors="replace") as fh:
        body_text = fh.read()
exempt_re = re.compile(r"^UX[- ]scar:\s*exempt\s+\S", re.I | re.M)
if exempt_re.search(body_text) or exempt_re.search(commit_bodies):
    print("check-ux-scar: ok (explicit UX-scar exemption provided)")
    sys.exit(0)

scar_tests = [p for p in added_or_modified if is_ux_scar_test(p)]
if not scar_tests:
    print(
        f"check-ux-scar: FAIL: UI/UX bugfix diff touches {', '.join(ui_files[:5])} without a UX scar regression test "
        "(add/extend web/e2e/regression/ux-invariants/ux-<issue>-<slug>.spec.ts or native iOS/Android UI invariant test; "
        "helper unit tests alone do not qualify; or add 'UX-scar: exempt <reason>' in a commit body)",
        file=sys.stderr,
    )
    sys.exit(1)

print(f"check-ux-scar: ok ({len(scar_tests)} scar test(s): {', '.join(scar_tests[:3])})")
PY
