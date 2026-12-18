#!/usr/bin/env bash
# Generic iOS/iPadOS SwiftUI static UI standards checker with ratcheting baseline support.
# Usage: check-ios-ui-standards.sh [--root <dir>] [--profile mobile|tv|both] [--config <json>] [--baseline <json>] [--write-baseline] [--play-compliance]
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: check-ios-ui-standards.sh [options]

Options:
  --root <dir>         Directory to scan (default: .)
  --profile <name>     Target profile: mobile, tv, or both (default: mobile)
  --config <json>      Optional JSON config file
  --baseline <json>    Optional ratcheting baseline JSON file
  --write-baseline     Write current counts to --baseline and exit 0
  --play-compliance    Enable store compliance checks (banned URL patterns, .strings parity)
  -h, --help           Show this help message and exit 0
EOF
}

root="."
profile="mobile"
config=""
baseline=""
write_baseline=0
play_compliance=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --root)
      [ "$#" -ge 2 ] || { echo "check-ios-ui-standards: --root requires a directory" >&2; exit 2; }
      root="$2"
      shift 2
      ;;
    --profile)
      [ "$#" -ge 2 ] || { echo "check-ios-ui-standards: --profile requires mobile|tv|both" >&2; exit 2; }
      profile="$2"
      shift 2
      ;;
    --config)
      [ "$#" -ge 2 ] || { echo "check-ios-ui-standards: --config requires a JSON path" >&2; exit 2; }
      config="$2"
      shift 2
      ;;
    --baseline)
      [ "$#" -ge 2 ] || { echo "check-ios-ui-standards: --baseline requires a JSON path" >&2; exit 2; }
      baseline="$2"
      shift 2
      ;;
    --write-baseline)
      write_baseline=1
      shift
      ;;
    --play-compliance)
      play_compliance=1
      shift
      ;;
    *)
      echo "check-ios-ui-standards: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$profile" in
  mobile|tv|both) ;;
  *)
    echo "check-ios-ui-standards: invalid --profile '$profile' (expected mobile, tv, or both)" >&2
    exit 2
    ;;
esac

if [ ! -d "$root" ]; then
  echo "check-ios-ui-standards: --root directory not found: $root" >&2
  exit 2
fi

if [ "$write_baseline" -eq 1 ] && [ -z "$baseline" ]; then
  echo "check-ios-ui-standards: --write-baseline requires --baseline <json>" >&2
  exit 2
fi

if [ -n "$config" ] && [ ! -f "$config" ]; then
  echo "check-ios-ui-standards: --config file not found: $config" >&2
  exit 2
fi

if [ -n "$baseline" ] && [ "$write_baseline" -eq 0 ] && [ ! -f "$baseline" ]; then
  echo "check-ios-ui-standards: --baseline file not found: $baseline" >&2
  exit 2
fi

lib=$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)
PYTHONPATH="$lib${PYTHONPATH:+:$PYTHONPATH}" PYTHONDONTWRITEBYTECODE=1 \
  python3 - "$root" "$profile" "$config" "$baseline" "$write_baseline" "$play_compliance" <<'PY'
import sys

# "python3 -" puts the current folder first on the import path. Never import from it.
sys.path = [p for p in sys.path if p]

import os
import re
from collections import defaultdict

import ui_standards as ui

TOOL = "check-ios-ui-standards"
SKIP_DIRS = {".git", ".build", "DerivedData", "Pods", "Carthage", "node_modules", ".swiftpm"}
DEFAULTS = {
    "theme_file_patterns": ["Theme", "Color", "Palette", "Token", "DesignSystem"],
    "root_tab_files": [],
    "sheet_file_patterns": ["Detail", "Edit", "Sheet", "Form", "Modal"],
    "ignore_paths": [],
    "banned_url_patterns": [],
}

HEX_ARGUMENT_RE = re.compile(r"\b(?:Color|UIColor)\s*\(\s*hex\s*:|\bColor\s*\(\s*red\s*:\s*[0-9]")
COLOR_STRING_RE = re.compile(r'\bColor\s*\(\s*(?=")')
HEX_LITERAL_RE = re.compile(r'"#[0-9A-Fa-f]{6,8}"')
LARGE_TITLE_RE = re.compile(r"\.navigationBarTitleDisplayMode\s*\(\s*\.large\s*\)")
POPOVER_RE = re.compile(r"\.popover\s*\(")
FIXED_FONT_RE = re.compile(r"\.font\s*\(\s*\.system\s*\(\s*size\s*:")
SCALED_FONT_RE = re.compile(r"\brelativeTo\s*:|\bScaledMetric\b")
FORM_HINT_RE = re.compile(r"\b(Form\s*\{|Form\s*\(|TextField\s*\(|SecureField\s*\(|DatePicker\s*\()")
ROOT_TAB_NAME_RE = re.compile(r"(Tab|Root|Home)View\.swift$")
ROOT_TAB_BODY_RE = re.compile(r"\bTabView\b|\.tabItem\s*\{")
TV_TOUCH_GESTURE_RE = re.compile(r"\.swipeActions\s*(?:\(|\{)|\bDragGesture\s*\(")
TV_FOCUS_FALLBACK_RE = re.compile(r"\.focusable\s*\(|\.onMoveCommand\s*\(")
# Runs on the code view, where string contents are blank but \( interpolations stay.
INTERPOLATED_KEY_RE = re.compile(r'\bLocalizedStringKey\s*\(\s*(#*)"(?:"")?[^"]*?\\\1\(')


def check_swift(full, rel, name, profile, config, add):
    code, text = ui.views(ui.read_source(full, rel), "swift", rel)
    hex_arguments = ui.matches_by_line(HEX_ARGUMENT_RE, code)
    hex_strings = {
        ui.line_of(code, call.start()) for call in COLOR_STRING_RE.finditer(code)
        if HEX_LITERAL_RE.match(text, call.end())
    }
    is_theme_file = ui.matches_any(rel, config["theme_file_patterns"])
    if config["root_tab_files"]:
        is_root_tab = ui.matches_any(rel, config["root_tab_files"])
    else:
        is_root_tab = bool(ROOT_TAB_NAME_RE.search(name) or ROOT_TAB_BODY_RE.search(code))
    is_sheet_file = bool(ui.matches_any(rel, config["sheet_file_patterns"]) or FORM_HINT_RE.search(code))
    has_tv_focus_fallback = bool(TV_FOCUS_FALLBACK_RE.search(code))

    interpolated_keys = ui.matches_by_line(INTERPOLATED_KEY_RE, code)
    previews = ui.preview_lines(code, "swift")
    for idx, line in enumerate(code.split("\n"), 1):
        if idx in previews:
            continue

        if is_root_tab and LARGE_TITLE_RE.search(line):
            add("ios_large_title_root_tab", rel, idx, "avoid .navigationBarTitleDisplayMode(.large) on root tab views")

        if is_sheet_file and POPOVER_RE.search(line):
            add("ios_popover_on_sheet", rel, idx, "avoid .popover( on detail/edit/form views; use .sheet or .fullScreenCover")

        if not is_theme_file and (idx in hex_arguments or idx in hex_strings):
            add("ios_hardcoded_hex_color", rel, idx, "hardcoded color outside theme/token file")

        if FIXED_FONT_RE.search(line) and not SCALED_FONT_RE.search(line):
            add("ios_fixed_font_size", rel, idx, "fixed .font(.system(size: ...)) without Dynamic Type scaling")

        if idx in interpolated_keys:
            add("swift_interpolated_localized_key", rel, idx,
                "LocalizedStringKey(\"...\\(x)\") looks up \"..._%@\", not the dynamic key; build the key in a String first")

        if profile in ("tv", "both") and TV_TOUCH_GESTURE_RE.search(line) and not has_tv_focus_fallback:
            add("ios_tv_touch_only_gesture", rel, idx, "touch-only gesture on tv profile without focus/moveCommand fallback")


def check_strings_parity(bundles, add):
    """bundles is {full bundle path: {locale folder: (rel, keys)}}."""
    for _, locales in sorted(bundles.items()):
        if len(locales) <= 1:
            continue
        base = "en.lproj" if "en.lproj" in locales else sorted(locales)[0]
        base_keys = locales[base][1]
        for locale, (rel, keys) in sorted(locales.items()):
            if locale == base:
                continue
            for key in sorted(base_keys - keys):
                add("play_strings_parity", rel, 1, f"missing key '{key}' (present in {base})")
            for key in sorted(keys - base_keys):
                add("play_strings_parity", rel, 1, f"extra key '{key}' (absent from {base})")


def main():
    root, profile, config_path, baseline_path = sys.argv[1:5]
    root = os.path.abspath(root)
    write_baseline = sys.argv[5] == "1"
    play = sys.argv[6] == "1"
    config = ui.load_config(config_path, DEFAULTS)
    if baseline_path and not write_baseline:
        ui.load_baseline(baseline_path)

    violations = []

    def add(rule, rel, line, message):
        violations.append((rule, rel, line, message))

    bundles = defaultdict(dict)

    for full, rel, name in ui.walk(root, SKIP_DIRS, config["ignore_paths"]):
        if name.endswith(".swift"):
            check_swift(full, rel, name, profile, config, add)
        if not play:
            continue

        folder_path = os.path.dirname(full)
        if name == "Localizable.strings" and folder_path.endswith(".lproj"):
            keys = ui.strings_file_keys(ui.read_marked_text(full, rel), rel)
            bundles[os.path.dirname(folder_path)][os.path.basename(folder_path)] = (rel, keys)

        if config["banned_url_patterns"] and name.endswith((".swift", ".strings", ".plist")):
            raw = ui.read_source(full, rel) if name.endswith(".swift") else ui.read_marked_text(full, rel)
            for line, pattern in ui.banned_hits(raw, config["banned_url_patterns"]):
                add("play_banned_url_patterns", rel, line, f"matched banned pattern '{pattern}'")

    if play:
        check_strings_parity(bundles, add)

    return ui.report("ios-ui-standards", profile, violations, baseline_path, write_baseline)


ui.run(TOOL, main)
PY
