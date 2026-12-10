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

python3 - "$root" "$profile" "$config" "$baseline" "$write_baseline" "$play_compliance" <<'PY'
import json
import os
import re
import sys
from collections import defaultdict

root = os.path.abspath(sys.argv[1])
profile = sys.argv[2]
config_path = sys.argv[3]
baseline_path = sys.argv[4]
write_baseline = sys.argv[5] == "1"
play_compliance = sys.argv[6] == "1"

cfg = {
    "theme_file_patterns": ["Theme", "Color", "Palette", "Token", "DesignSystem"],
    "root_tab_files": [],
    "sheet_file_patterns": ["Detail", "Edit", "Sheet", "Form", "Modal"],
    "ignore_paths": [],
    "banned_url_patterns": [],
}
if config_path:
    try:
        with open(config_path, "r", encoding="utf-8") as f:
            user_cfg = json.load(f)
        if not isinstance(user_cfg, dict):
            raise ValueError("config must be a JSON object")
        for k in cfg:
            if k in user_cfg and isinstance(user_cfg[k], list):
                cfg[k] = user_cfg[k]
    except Exception as exc:
        print(f"check-ios-ui-standards: invalid config {config_path}: {exc}", file=sys.stderr)
        sys.exit(2)

SKIP_DIRS = {".git", ".build", "DerivedData", "Pods", "Carthage", "node_modules", ".swiftpm"}

violations = []


def add_violation(rule, relpath, lineno, msg):
    violations.append((rule, relpath, lineno, msg))


def is_ignored(relpath):
    for pat in cfg["ignore_paths"]:
        if pat and pat in relpath:
            return True
    return False


def matches_any_pattern(text, patterns):
    for pat in patterns:
        if pat and pat in text:
            return True
    return False


def read_text_strict(full, rel):
    try:
        with open(full, "r", encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError as exc:
        print(f"check-ios-ui-standards: cannot read {rel}: {exc}", file=sys.stderr)
        sys.exit(2)


def iter_files():
    def on_walk_error(exc):
        print(f"check-ios-ui-standards: cannot traverse directory {exc.filename}: {exc}", file=sys.stderr)
        sys.exit(2)

    for dirpath, dirnames, filenames in os.walk(root, onerror=on_walk_error):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            if is_ignored(rel):
                continue
            yield full, rel, name


HEX_COLOR_RE = re.compile(
    r"(?:\bColor\s*\(\s*hex\s*:|\bUIColor\s*\(\s*hex\s*:|\bColor\s*\(\s*red\s*:\s*[0-9]|\bColor\s*\(\s*\"#[0-9A-Fa-f]{6,8}\")"
)
LARGE_TITLE_RE = re.compile(r"\.navigationBarTitleDisplayMode\s*\(\s*\.large\s*\)")
POPOVER_RE = re.compile(r"\.popover\s*\(")
FIXED_FONT_RE = re.compile(r"\.font\s*\(\s*\.system\s*\(\s*size\s*:")
FORM_HINT_RE = re.compile(r"\b(Form\s*\{|Form\s*\(|TextField\s*\(|SecureField\s*\(|DatePicker\s*\()")
ROOT_TAB_NAME_RE = re.compile(r"(Tab|Root|Home)View\.swift$")
ROOT_TAB_BODY_RE = re.compile(r"\bTabView\b|\.tabItem\s*\{")
TV_TOUCH_GESTURE_RE = re.compile(r"\.swipeActions\s*(?:\(|\{)|\bDragGesture\s*\(")
TV_FOCUS_FALLBACK_RE = re.compile(r"\.focusable\s*\(|\.onMoveCommand\s*\(")
STRINGS_KEY_RE = re.compile(r'^\s*"([^"]+)"\s*=')

banned_regexes = []
if play_compliance:
    for raw_pat in cfg["banned_url_patterns"]:
        try:
            banned_regexes.append((raw_pat, re.compile(raw_pat)))
        except re.error as exc:
            print(f"check-ios-ui-standards: invalid regex in banned_url_patterns '{raw_pat}': {exc}", file=sys.stderr)
            sys.exit(2)

lproj_groups = defaultdict(dict)

for full, rel, name in iter_files():
    if play_compliance and name == "Localizable.strings" and ".lproj/" in rel:
        locale_dir = os.path.basename(os.path.dirname(full))
        bundle_root = os.path.relpath(os.path.dirname(os.path.dirname(full)), root).replace(os.sep, "/")
        keys = set()
        for line in read_text_strict(full, rel).splitlines():
            m = STRINGS_KEY_RE.match(line)
            if m:
                keys.add(m.group(1))
        lproj_groups[bundle_root][locale_dir] = (rel, keys)

    if play_compliance and banned_regexes and name.endswith((".swift", ".strings", ".plist")):
        for idx, line in enumerate(read_text_strict(full, rel).splitlines(), 1):
            for raw_pat, cre in banned_regexes:
                if cre.search(line):
                    add_violation(
                        "play_banned_url_patterns",
                        rel,
                        idx,
                        f"matched banned pattern '{raw_pat}'",
                    )

    if not name.endswith(".swift"):
        continue

    content = read_text_strict(full, rel)

    lines = content.splitlines()
    is_theme_file = matches_any_pattern(rel, cfg["theme_file_patterns"])
    if cfg["root_tab_files"]:
        is_root_tab = matches_any_pattern(rel, cfg["root_tab_files"]) or matches_any_pattern(name, cfg["root_tab_files"])
    else:
        is_root_tab = bool(ROOT_TAB_NAME_RE.search(name) or ROOT_TAB_BODY_RE.search(content))

    is_sheet_file = bool(matches_any_pattern(rel, cfg["sheet_file_patterns"]) or FORM_HINT_RE.search(content))
    has_tv_focus_fallback = bool(TV_FOCUS_FALLBACK_RE.search(content))

    in_preview = False
    preview_depth = 0
    for idx, line in enumerate(lines, 1):
        stripped = line.strip()
        if stripped.startswith("//"):
            continue

        if re.match(r"^#Preview\b", stripped) or "PreviewProvider" in stripped:
            in_preview = True
            preview_depth = line.count("{") - line.count("}")
            continue
        if in_preview:
            preview_depth += line.count("{") - line.count("}")
            if preview_depth <= 0:
                in_preview = False
            continue

        if is_root_tab and LARGE_TITLE_RE.search(line):
            add_violation(
                "ios_large_title_root_tab",
                rel,
                idx,
                "avoid .navigationBarTitleDisplayMode(.large) on root tab views",
            )

        if is_sheet_file and POPOVER_RE.search(line):
            add_violation(
                "ios_popover_on_sheet",
                rel,
                idx,
                "avoid .popover( on detail/edit/form views; use .sheet or .fullScreenCover",
            )

        if not is_theme_file and HEX_COLOR_RE.search(line):
            add_violation(
                "ios_hardcoded_hex_color",
                rel,
                idx,
                "hardcoded color outside theme/token file",
            )

        if FIXED_FONT_RE.search(line) and "relativeTo:" not in line and "ScaledMetric" not in line:
            add_violation(
                "ios_fixed_font_size",
                rel,
                idx,
                "fixed .font(.system(size: ...)) without Dynamic Type scaling",
            )

        if profile in ("tv", "both") and TV_TOUCH_GESTURE_RE.search(line) and not has_tv_focus_fallback:
            add_violation(
                "ios_tv_touch_only_gesture",
                rel,
                idx,
                "touch-only gesture on tv profile without focus/moveCommand fallback",
            )

if play_compliance:
    for _, lproj_strings in sorted(lproj_groups.items()):
        if len(lproj_strings) <= 1:
            continue
        base_locale = "en.lproj" if "en.lproj" in lproj_strings else sorted(lproj_strings.keys())[0]
        _, base_keys = lproj_strings[base_locale]
        for loc, (rel, keys) in sorted(lproj_strings.items()):
            if loc == base_locale:
                continue
            missing = sorted(base_keys - keys)
            extra = sorted(keys - base_keys)
            for k in missing:
                add_violation("play_strings_parity", rel, 1, f"missing key '{k}' (present in {base_locale})")
            for k in extra:
                add_violation("play_strings_parity", rel, 1, f"extra key '{k}' (absent from {base_locale})")

counts = defaultdict(int)
for rule, _, _, _ in violations:
    counts[rule] += 1

sorted_counts = dict(sorted(counts.items()))

if write_baseline:
    parent = os.path.dirname(os.path.abspath(baseline_path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(baseline_path, "w", encoding="utf-8") as f:
        json.dump(sorted_counts, f, indent=2, sort_keys=True)
        f.write("\n")
    print(f"Wrote baseline to {baseline_path} ({sum(sorted_counts.values())} total findings)")
    sys.exit(0)

for rule, rel, idx, msg in violations:
    print(f"{rel}:{idx}: [{rule}] {msg}")

if baseline_path:
    try:
        with open(baseline_path, "r", encoding="utf-8") as f:
            raw_base = json.load(f)
        if not isinstance(raw_base, dict):
            raise ValueError("baseline must be a JSON object")
        base_counts = raw_base.get("counts", raw_base) if isinstance(raw_base.get("counts"), dict) else raw_base
    except Exception as exc:
        print(f"check-ios-ui-standards: invalid baseline {baseline_path}: {exc}", file=sys.stderr)
        sys.exit(2)

    all_rules = sorted(set(sorted_counts.keys()) | set(base_counts.keys()))
    failed = False
    for rule in all_rules:
        actual = int(sorted_counts.get(rule, 0))
        allowed = int(base_counts.get(rule, 0))
        if actual > allowed:
            print(f"FAIL regression: {rule} actual={actual} > baseline={allowed}", file=sys.stderr)
            failed = True
        elif actual < allowed:
            print(
                f"FAIL stale baseline: {rule} actual={actual} < baseline={allowed} "
                f"(rerun with --write-baseline to ratchet down)",
                file=sys.stderr,
            )
            failed = True
    if failed:
        sys.exit(1)
    print(f"PASS ios-ui-standards (profile={profile}, findings={sum(sorted_counts.values())}, matches baseline)")
    sys.exit(0)

if violations:
    print(f"FAIL ios-ui-standards: {len(violations)} violation(s) found", file=sys.stderr)
    sys.exit(1)

print(f"PASS ios-ui-standards (profile={profile}, 0 violations)")
sys.exit(0)
PY
