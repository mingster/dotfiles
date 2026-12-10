#!/usr/bin/env bash
# Generic Android Jetpack Compose (mobile + TV) static UI standards checker with ratcheting baseline and Play compliance.
# Usage: check-android-ui-standards.sh [--root <dir>] [--profile mobile|tv|both] [--config <json>] [--baseline <json>] [--write-baseline] [--play-compliance]
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: check-android-ui-standards.sh [options]

Options:
  --root <dir>         Directory to scan (default: .)
  --profile <name>     Target profile: mobile, tv, or both (default: mobile)
  --config <json>      Optional JSON config file
  --baseline <json>    Optional ratcheting baseline JSON file
  --write-baseline     Write current counts to --baseline and exit 0
  --play-compliance    Enable Play Store compliance checks (16 KB packaging, monochrome icon, strings.xml parity, banned URLs)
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
      [ "$#" -ge 2 ] || { echo "check-android-ui-standards: --root requires a directory" >&2; exit 2; }
      root="$2"
      shift 2
      ;;
    --profile)
      [ "$#" -ge 2 ] || { echo "check-android-ui-standards: --profile requires mobile|tv|both" >&2; exit 2; }
      profile="$2"
      shift 2
      ;;
    --config)
      [ "$#" -ge 2 ] || { echo "check-android-ui-standards: --config requires a JSON path" >&2; exit 2; }
      config="$2"
      shift 2
      ;;
    --baseline)
      [ "$#" -ge 2 ] || { echo "check-android-ui-standards: --baseline requires a JSON path" >&2; exit 2; }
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
      echo "check-android-ui-standards: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$profile" in
  mobile|tv|both) ;;
  *)
    echo "check-android-ui-standards: invalid --profile '$profile' (expected mobile, tv, or both)" >&2
    exit 2
    ;;
esac

if [ ! -d "$root" ]; then
  echo "check-android-ui-standards: --root directory not found: $root" >&2
  exit 2
fi

if [ "$write_baseline" -eq 1 ] && [ -z "$baseline" ]; then
  echo "check-android-ui-standards: --write-baseline requires --baseline <json>" >&2
  exit 2
fi

if [ -n "$config" ] && [ ! -f "$config" ]; then
  echo "check-android-ui-standards: --config file not found: $config" >&2
  exit 2
fi

if [ -n "$baseline" ] && [ "$write_baseline" -eq 0 ] && [ ! -f "$baseline" ]; then
  echo "check-android-ui-standards: --baseline file not found: $baseline" >&2
  exit 2
fi

python3 - "$root" "$profile" "$config" "$baseline" "$write_baseline" "$play_compliance" <<'PY'
import json
import os
import re
import sys
import xml.etree.ElementTree as ET
from collections import defaultdict

root = os.path.abspath(sys.argv[1])
profile = sys.argv[2]
config_path = sys.argv[3]
baseline_path = sys.argv[4]
write_baseline = sys.argv[5] == "1"
play_compliance = sys.argv[6] == "1"

cfg = {
    "theme_file_patterns": ["Theme", "Color", "Palette", "Token", "DesignSystem"],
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
        print(f"check-android-ui-standards: invalid config {config_path}: {exc}", file=sys.stderr)
        sys.exit(2)

SKIP_DIRS = {".git", "build", ".gradle", ".idea", "node_modules"}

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
        print(f"check-android-ui-standards: cannot read {rel}: {exc}", file=sys.stderr)
        sys.exit(2)


def strip_c_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"//[^\n]*", "", text)
    return text


def iter_files():
    def on_walk_error(exc):
        print(f"check-android-ui-standards: cannot traverse directory {exc.filename}: {exc}", file=sys.stderr)
        sys.exit(2)

    for dirpath, dirnames, filenames in os.walk(root, onerror=on_walk_error):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            if is_ignored(rel):
                continue
            yield full, rel, name


HEX_COLOR_RE = re.compile(r"\bColor\s*\(\s*0x[0-9A-Fa-f]{6,8}\s*\)")
HARDCODED_TEXT_RE = re.compile(r'\bText\s*\(\s*(?:text\s*=\s*)?"([^"\\]*(?:\\.[^"\\]*)*)"')
LETTER_RE = re.compile(r"[A-Za-z\u00C0-\u024F\u3040-\u30FF\u4E00-\u9FFF]")
ICON_CALL_RE = re.compile(r"\bIcon\s*\(")
ICON_BUTTON_RE = re.compile(r"\bIconButton\s*\(")
TOUCH_SIZE_RE = re.compile(
    r"\.(?:size|width|height|sizeIn|defaultMinSize)\s*\([^)]*?([0-9]+(?:\.[0-9]+)?)\.dp"
)
INTERACTIVE_HINT_RE = re.compile(
    r"\b(?:Button|IconButton|TextButton|OutlinedButton|FilledTonalButton|Checkbox|Switch|RadioButton)\b|\.(?:clickable|toggleable|selectable)\s*\("
)
FONT_SP_RE = re.compile(r"\bfontSize\s*=\s*([0-9]+(?:\.[0-9]+)?)\.sp\b")
FONT_DP_RE = re.compile(r"\bfontSize\s*=\s*([0-9]+(?:\.[0-9]+)?)\.dp\b")
RUN_CATCHING_RE = re.compile(r"\brunCatching\s*(?:\{|\()")
GLOBAL_SCOPE_RE = re.compile(r"\bGlobalScope\.(?:launch|async)\b")
MODAL_RE = re.compile(r"\b(AlertDialog|ModalBottomSheet)\s*\(")
TV_TOUCH_GESTURE_RE = re.compile(
    r"\b(?:SwipeToDismissBox|SwipeToDismiss|detectHorizontalDragGestures|detectVerticalDragGestures|detectDragGestures)\b|\.(?:draggable|swipeable)\s*\("
)
TV_DPAD_FALLBACK_RE = re.compile(r"\b(?:onKeyEvent|onPreviewKeyEvent|KeyEvent)\b")
ANDROID_BLOCK_RE = re.compile(r"\bandroid\s*\{")
LEGACY_PACKAGING_FALSE_RE = re.compile(r"\buseLegacyPackaging\s*=?\s*false\b")

banned_regexes = []
if play_compliance:
    for raw_pat in cfg["banned_url_patterns"]:
        try:
            banned_regexes.append((raw_pat, re.compile(raw_pat)))
        except re.error as exc:
            print(f"check-android-ui-standards: invalid regex in banned_url_patterns '{raw_pat}': {exc}", file=sys.stderr)
            sys.exit(2)


def extract_paren_block(lines, start_idx, col_start):
    depth = 0
    buf = []
    started = False
    for i in range(start_idx, min(len(lines), start_idx + 20)):
        seg = lines[i][col_start:] if i == start_idx else lines[i]
        for ch in seg:
            if ch == "(":
                depth += 1
                started = True
            elif ch == ")":
                depth -= 1
            buf.append(ch)
            if started and depth == 0:
                return "".join(buf)
        buf.append("\n")
    return "".join(buf)


strings_xml_groups = defaultdict(dict)

for full, rel, name in iter_files():
    if play_compliance and banned_regexes and (name.endswith((".kt", ".xml", ".gradle", ".gradle.kts"))):
        for idx, line in enumerate(read_text_strict(full, rel).splitlines(), 1):
            for raw_pat, cre in banned_regexes:
                if cre.search(line):
                    add_violation(
                        "play_banned_url_patterns",
                        rel,
                        idx,
                        f"matched banned pattern '{raw_pat}'",
                    )

    if play_compliance and name in ("build.gradle", "build.gradle.kts"):
        gtext = strip_c_comments(read_text_strict(full, rel))
        if ANDROID_BLOCK_RE.search(gtext) and not LEGACY_PACKAGING_FALSE_RE.search(gtext):
            add_violation(
                "play_16kb_packaging",
                rel,
                1,
                "android block missing packaging.jniLibs.useLegacyPackaging = false for 16 KB page size compliance",
            )

    if play_compliance and name.endswith(".xml"):
        xtext = read_text_strict(full, rel)
        if "<adaptive-icon" in xtext and "<monochrome" not in xtext:
            add_violation(
                "play_monochrome_icon",
                rel,
                1,
                "<adaptive-icon> missing <monochrome> layer",
            )
        parent_dir = os.path.basename(os.path.dirname(full))
        if name == "strings.xml" and (parent_dir == "values" or parent_dir.startswith("values-")):
            res_root = os.path.relpath(os.path.dirname(os.path.dirname(full)), root).replace(os.sep, "/")
            keys = set()
            try:
                tree = ET.fromstring(xtext)
                for elem in tree.findall("string"):
                    if elem.attrib.get("translatable") == "false":
                        continue
                    k = elem.attrib.get("name")
                    if k:
                        keys.add(k)
            except ET.ParseError as exc:
                print(f"check-android-ui-standards: malformed XML {rel}: {exc}", file=sys.stderr)
                sys.exit(2)
            strings_xml_groups[res_root][parent_dir] = (rel, keys)

    if not name.endswith(".kt"):
        continue

    content = read_text_strict(full, rel)

    lines = content.splitlines()
    is_theme_file = matches_any_pattern(rel, cfg["theme_file_patterns"])
    has_dpad_fallback = bool(TV_DPAD_FALLBACK_RE.search(content))

    in_preview = False
    preview_pending = False
    preview_depth = 0
    brace_depth = 0
    paren_depth = 0
    modal_stack = []
    icon_button_depth = None

    for idx, line in enumerate(lines, 1):
        stripped = line.strip()
        if stripped.startswith("//"):
            continue

        if re.match(r"^@Preview\b", stripped):
            preview_pending = True
            continue
        if preview_pending and not stripped.startswith("@"):
            if "{" in line:
                in_preview = True
                preview_pending = False
                preview_depth = line.count("{") - line.count("}")
                if preview_depth <= 0:
                    in_preview = False
                continue
        elif in_preview:
            preview_depth += line.count("{") - line.count("}")
            if preview_depth <= 0:
                in_preview = False
            continue

        open_b = line.count("{")
        close_b = line.count("}")
        open_p = line.count("(")
        close_p = line.count(")")

        if ICON_BUTTON_RE.search(line):
            icon_button_depth = brace_depth + open_b - close_b
            if open_b == 0:
                icon_button_depth = brace_depth + 1

        if not is_theme_file and HEX_COLOR_RE.search(line):
            add_violation(
                "android_hardcoded_color",
                rel,
                idx,
                "hardcoded Color(0x...) outside theme/token file",
            )

        tm = HARDCODED_TEXT_RE.search(line)
        if tm and LETTER_RE.search(tm.group(1)):
            add_violation(
                "android_hardcoded_text",
                rel,
                idx,
                "hardcoded visible string in Text(...); use stringResource()",
            )

        im = ICON_CALL_RE.search(line)
        if im:
            block = extract_paren_block(lines, idx - 1, im.start())
            if "contentDescription" not in block:
                add_violation(
                    "android_missing_content_description",
                    rel,
                    idx,
                    "Icon(...) missing contentDescription parameter",
                )
            elif icon_button_depth is not None and re.search(r"\bcontentDescription\s*=\s*null\b", block):
                add_violation(
                    "android_missing_content_description",
                    rel,
                    idx,
                    "IconButton action Icon(...) has contentDescription = null",
                )

        tsm = TOUCH_SIZE_RE.search(line)
        if tsm:
            val = float(tsm.group(1))
            if 0 < val < 48.0:
                window = "\n".join(lines[max(0, idx - 4) : min(len(lines), idx + 3)])
                if INTERACTIVE_HINT_RE.search(window):
                    add_violation(
                        "android_small_touch_target",
                        rel,
                        idx,
                        f"interactive touch target {tsm.group(1)}.dp is smaller than 48.dp",
                    )

        fsp = FONT_SP_RE.search(line)
        if fsp and float(fsp.group(1)) < 11.0:
            add_violation(
                "android_small_or_dp_font_size",
                rel,
                idx,
                f"fontSize {fsp.group(1)}.sp is below 11.sp minimum",
            )
        fdp = FONT_DP_RE.search(line)
        if fdp:
            add_violation(
                "android_small_or_dp_font_size",
                rel,
                idx,
                f"fontSize uses .dp ({fdp.group(1)}.dp) instead of .sp",
            )

        if RUN_CATCHING_RE.search(line):
            window = "\n".join(lines[idx - 1 : min(len(lines), idx + 15)])
            if "CancellationException" not in window:
                add_violation(
                    "android_runcatching_cancellation",
                    rel,
                    idx,
                    "runCatching without CancellationException rethrow guard",
                )

        if GLOBAL_SCOPE_RE.search(line):
            add_violation(
                "android_global_scope",
                rel,
                idx,
                "GlobalScope.launch/async breaks structured concurrency",
            )

        mm = MODAL_RE.search(line)
        if mm:
            if modal_stack:
                add_violation(
                    "android_nested_modal",
                    rel,
                    idx,
                    f"nested {mm.group(1)} inside {modal_stack[-1][0]}",
                )
            modal_stack.append((mm.group(1), paren_depth, brace_depth))

        if profile in ("tv", "both") and TV_TOUCH_GESTURE_RE.search(line) and not has_dpad_fallback:
            add_violation(
                "android_tv_touch_only_gesture",
                rel,
                idx,
                "touch-only gesture on tv profile without D-pad onKeyEvent fallback",
            )

        brace_depth += open_b - close_b
        paren_depth += open_p - close_p
        while (
            modal_stack
            and paren_depth <= modal_stack[-1][1]
            and brace_depth <= modal_stack[-1][2]
            and (close_p > 0 or close_b > 0)
        ):
            modal_stack.pop()
        if icon_button_depth is not None and brace_depth < icon_button_depth and close_b > 0:
            icon_button_depth = None

if play_compliance:
    for _, strings_xml_files in sorted(strings_xml_groups.items()):
        if "values" not in strings_xml_files or len(strings_xml_files) <= 1:
            continue
        _, base_keys = strings_xml_files["values"]
        for folder, (rel, keys) in sorted(strings_xml_files.items()):
            if folder == "values":
                continue
            missing = sorted(base_keys - keys)
            extra = sorted(keys - base_keys)
            for k in missing:
                add_violation("play_strings_parity", rel, 1, f"missing string key '{k}' (present in values/strings.xml)")
            for k in extra:
                add_violation("play_strings_parity", rel, 1, f"extra string key '{k}' (absent from values/strings.xml)")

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
        print(f"check-android-ui-standards: invalid baseline {baseline_path}: {exc}", file=sys.stderr)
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
    print(f"PASS android-ui-standards (profile={profile}, findings={sum(sorted_counts.values())}, matches baseline)")
    sys.exit(0)

if violations:
    print(f"FAIL android-ui-standards: {len(violations)} violation(s) found", file=sys.stderr)
    sys.exit(1)

print(f"PASS android-ui-standards (profile={profile}, 0 violations)")
sys.exit(0)
PY
