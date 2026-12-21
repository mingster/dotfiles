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

TOOL = "check-android-ui-standards"
SKIP_DIRS = {".git", "build", ".gradle", ".idea", "node_modules"}
DEFAULTS = {
    "theme_file_patterns": ["Theme", "Color", "Palette", "Token", "DesignSystem"],
    "ignore_paths": [],
    "banned_url_patterns": [],
    # Rules that run only when named here, so turning one on never breaks an existing baseline.
    "opt_in_rules": [],
}
OPT_IN_RULES = {"android_form_error_without_focus"}

HEX_COLOR_RE = re.compile(r"\bColor\s*\(\s*0x[0-9A-Fa-f]{6,8}\s*\)")
TEXT_CALL_RE = re.compile(r'\bText\s*\(\s*(?:text\s*=\s*)?(?=")')
LITERAL_RE = re.compile(r'"""(.*?)"""|"((?:[^"\\\n]|\\.)*)"', re.S)
LETTER_RE = re.compile(r"[A-Za-zÀ-ɏ぀-ヿ一-鿿]")
ICON_CALL_RE = re.compile(r"\bIcon\s*\(")
ICON_BUTTON_RE = re.compile(r"\bIconButton\s*\(")
BRACE_RE = re.compile(r"[{}]")
DESCRIPTION_RE = re.compile(r"\bcontentDescription\b")
NULL_DESCRIPTION_RE = re.compile(r"\bcontentDescription\s*=\s*null\b")
TOUCH_SIZE_RE = re.compile(
    r"\.(?:size|width|height|sizeIn|defaultMinSize)\s*\([^)]*?([0-9]+(?:\.[0-9]+)?)\.dp"
)
INTERACTIVE_HINT_RE = re.compile(
    r"\b(?:Button|IconButton|TextButton|OutlinedButton|FilledTonalButton|Checkbox|Switch|RadioButton)\b|\.(?:clickable|toggleable|selectable)\s*\("
)
FONT_SP_RE = re.compile(r"\bfontSize\s*=\s*([0-9]+(?:\.[0-9]+)?)\.sp\b")
FONT_DP_RE = re.compile(r"\bfontSize\s*=\s*([0-9]+(?:\.[0-9]+)?)\.dp\b")
RUN_CATCHING_RE = re.compile(r"\brunCatching\s*(?:\{|\()")
CANCELLATION_RE = re.compile(r"\bCancellationException\b")
GLOBAL_SCOPE_RE = re.compile(r"\bGlobalScope\.(?:launch|async)\b")
MODAL_RE = re.compile(r"\b(AlertDialog|ModalBottomSheet)\s*\(")
TV_TOUCH_GESTURE_RE = re.compile(
    r"\b(?:SwipeToDismissBox|SwipeToDismiss|detectHorizontalDragGestures|detectVerticalDragGestures|detectDragGestures)\b|\.(?:draggable|swipeable)\s*\("
)
TV_DPAD_FALLBACK_RE = re.compile(r"\b(?:onKeyEvent|onPreviewKeyEvent|KeyEvent)\b")
TEXT_INPUT_RE = re.compile(r"\b(?:OutlinedTextField|TextField|BasicTextField)\s*\(")
ALERT_DIALOG_RE = re.compile(r"\bAlertDialog\s*\(")
ERROR_WORD_RE = re.compile(r"(?i)error")
COLOR_SCHEME_RE = re.compile(r"\bcolorScheme\.\w+")
FOCUS_MOVE_RE = re.compile(r"\bFocusRequester\b|\.focusRequester\s*\(|\bLocalFocusManager\b")


def icon_button_spans(code, previews, rel):
    spans = []
    for match in ICON_BUTTON_RE.finditer(code):
        if ui.line_of(code, match.start()) in previews:
            continue
        call_end = match.start() + len(ui.balanced_call(code, match.start(), rel))
        after = call_end
        while after < len(code) and code[after].isspace():
            after += 1
        if code[after : after + 1] == "{":
            depth = 0
            end = None
            for brace in BRACE_RE.finditer(code, after):
                depth += 1 if brace.group() == "{" else -1
                if depth == 0:
                    end = brace.end()
                    break
            if end is None:
                raise ui.CannotVerify(f"unbalanced braces at {rel}:{ui.line_of(code, after)}")
        else:
            end = call_end
        spans.append((match.start(), end))
    return spans


def check_form_error_focus(code, text, previews, rel, add):
    """A form that shows an error dialog must move focus to the field to fix. One finding per file."""
    if FOCUS_MOVE_RE.search(code) or not TEXT_INPUT_RE.search(code):
        return
    for match in ALERT_DIALOG_RE.finditer(code):
        line = ui.line_of(code, match.start())
        if line in previews:
            continue
        block = text[match.start() : match.start() + len(ui.balanced_call(code, match.start(), rel))]
        # colorScheme.error is a red color, often on a destructive button, not an error message.
        if ERROR_WORD_RE.search(COLOR_SCHEME_RE.sub("", block)):
            add("android_form_error_without_focus", rel, line,
                "form shows an error AlertDialog but never moves focus to the field (use FocusRequester)")
            return


def check_kotlin(full, rel, profile, config, add):
    code, text = ui.views(ui.read_source(full, rel), "kotlin", rel)
    lines = code.split("\n")
    offsets = [0]
    for line in lines:
        offsets.append(offsets[-1] + len(line) + 1)
    text_calls = ui.all_matches_by_line(TEXT_CALL_RE, code)
    colors = ui.matches_by_line(HEX_COLOR_RE, code)
    icon_calls = ui.all_matches_by_line(ICON_CALL_RE, code)
    is_theme_file = ui.matches_any(rel, config["theme_file_patterns"])
    has_dpad_fallback = bool(TV_DPAD_FALLBACK_RE.search(code))

    previews = ui.preview_lines(code, "kotlin")
    if "android_form_error_without_focus" in config["opt_in_rules"]:
        check_form_error_focus(code, text, previews, rel, add)
    ib_spans = icon_button_spans(code, previews, rel)
    brace_depth = 0
    paren_depth = 0
    modal_stack = []

    for idx, line in enumerate(lines, 1):
        if idx in previews:
            continue

        open_b = line.count("{")
        close_b = line.count("}")
        open_p = line.count("(")
        close_p = line.count(")")

        if not is_theme_file and idx in colors:
            add("android_hardcoded_color", rel, idx, "hardcoded Color(0x...) outside theme/token file")

        for match in text_calls.get(idx, ()):
            literal = LITERAL_RE.match(text, match.end())
            if literal and LETTER_RE.search(literal.group(1) or literal.group(2) or ""):
                add("android_hardcoded_text", rel, idx, "hardcoded visible string in Text(...); use stringResource()")

        for match in icon_calls.get(idx, ()):
            block = ui.balanced_call(code, match.start(), rel)
            if not DESCRIPTION_RE.search(block):
                add("android_missing_content_description", rel, idx, "Icon(...) missing contentDescription parameter")
            elif any(start <= match.start() < end for start, end in ib_spans) and NULL_DESCRIPTION_RE.search(block):
                add("android_missing_content_description", rel, idx, "IconButton action Icon(...) has contentDescription = null")

        tsm = TOUCH_SIZE_RE.search(line)
        if tsm and 0 < float(tsm.group(1)) < 48.0:
            window = "\n".join(lines[max(0, idx - 4) : idx + 3])
            if INTERACTIVE_HINT_RE.search(window):
                add("android_small_touch_target", rel, idx, f"interactive touch target {tsm.group(1)}.dp is smaller than 48.dp")

        fsp = FONT_SP_RE.search(line)
        if fsp and float(fsp.group(1)) < 11.0:
            add("android_small_or_dp_font_size", rel, idx, f"fontSize {fsp.group(1)}.sp is below 11.sp minimum")
        fdp = FONT_DP_RE.search(line)
        if fdp:
            add("android_small_or_dp_font_size", rel, idx, f"fontSize uses .dp ({fdp.group(1)}.dp) instead of .sp")

        rcm = RUN_CATCHING_RE.search(line)
        if rcm:
            start = offsets[idx - 1] + rcm.start()
            end = offsets[min(len(lines), idx + 15)]
            following = RUN_CATCHING_RE.search(code, offsets[idx - 1] + rcm.end(), end)
            if following:
                end = following.start()
            if not CANCELLATION_RE.search(code[start:end]):
                add("android_runcatching_cancellation", rel, idx, "runCatching without CancellationException rethrow guard")

        if GLOBAL_SCOPE_RE.search(line):
            add("android_global_scope", rel, idx, "GlobalScope.launch/async breaks structured concurrency")

        mm = MODAL_RE.search(line)
        if mm:
            if modal_stack:
                add("android_nested_modal", rel, idx, f"nested {mm.group(1)} inside {modal_stack[-1][0]}")
            modal_stack.append((mm.group(1), paren_depth, brace_depth))

        if profile in ("tv", "both") and TV_TOUCH_GESTURE_RE.search(line) and not has_dpad_fallback:
            add("android_tv_touch_only_gesture", rel, idx, "touch-only gesture on tv profile without D-pad onKeyEvent fallback")

        brace_depth += open_b - close_b
        paren_depth += open_p - close_p
        while (
            modal_stack
            and paren_depth <= modal_stack[-1][1]
            and brace_depth <= modal_stack[-1][2]
            and (close_p > 0 or close_b > 0)
        ):
            modal_stack.pop()


def check_strings_parity(strings_files, add):
    """strings_files is {full res folder path: {values folder name: (rel, keys)}}."""
    for _, folders in sorted(strings_files.items()):
        base = folders.get("values")
        for folder, (rel, keys) in sorted(folders.items()):
            if folder == "values":
                continue
            if base is None:
                add("play_strings_parity", rel, 1, "no values/strings.xml beside this locale")
                continue
            for tag, name in sorted(base[1] - keys):
                add("play_strings_parity", rel, 1, f"missing {tag} '{name}' (present in values/strings.xml)")
            for tag, name in sorted(keys - base[1]):
                add("play_strings_parity", rel, 1, f"extra {tag} '{name}' (absent from values/strings.xml)")


def plural(count, word):
    return f"{count} {word}{'' if count == 1 else 's'}"


def main():
    root, profile, config_path, baseline_path = sys.argv[1:5]
    root = os.path.abspath(root)
    write_baseline = sys.argv[5] == "1"
    play = sys.argv[6] == "1"
    config = ui.load_config(config_path, DEFAULTS)
    unknown = sorted(set(config["opt_in_rules"]) - OPT_IN_RULES)
    if unknown:
        raise ui.CannotVerify(f"invalid config {config_path}: unknown opt_in_rules {', '.join(unknown)}")
    if baseline_path and not write_baseline:
        ui.load_baseline(baseline_path)

    violations = []

    def add(rule, rel, line, message):
        violations.append((rule, rel, line, message))

    build_files = build_subjects = icons = strings_count = 0
    strings_files = defaultdict(dict)

    for full, rel, name in ui.walk(root, SKIP_DIRS, config["ignore_paths"]):
        if name.endswith(".kt"):
            check_kotlin(full, rel, profile, config, add)
        if not play:
            continue

        if config["banned_url_patterns"] and name.endswith((".kt", ".xml", ".gradle", ".gradle.kts")):
            raw = ui.read_marked_text(full, rel) if name.endswith(".xml") else ui.read_source(full, rel)
            for line, pattern in ui.banned_hits(raw, config["banned_url_patterns"]):
                add("play_banned_url_patterns", rel, line, f"matched banned pattern '{pattern}'")

        if name.endswith((".gradle", ".gradle.kts")):
            is_build_file = name in ("build.gradle", "build.gradle.kts")
            source = ui.read_source(full, rel)
            # Other Gradle files need no setting, so they are parsed only when they name the flag.
            if is_build_file or ui.GRADLE_FLAG_MENTION.search(source):
                language = "kotlin" if name.endswith(".kts") else "groovy"
                code, text = ui.views(source, language, rel)
                android, has_setting, others = ui.gradle_16kb(code, text, rel)
                for line in others:
                    add("play_16kb_packaging", rel, line,
                        "only 'useLegacyPackaging = false' in android.packaging.jniLibs is allowed; "
                        "record a genuine read in the baseline (16 KB page size)")
                if is_build_file:
                    build_files += 1
                    build_subjects += android
                    if android and not has_setting:
                        add("play_16kb_packaging", rel, 1,
                            "android.packaging.jniLibs.useLegacyPackaging = false is missing (16 KB page size)")

        folder_path = os.path.dirname(full)
        folder = os.path.basename(folder_path)
        if name.endswith(".xml") and folder.startswith(("mipmap", "drawable")):
            tree = ui.parse_xml(full, rel)
            if tree.tag == "adaptive-icon":
                icons += 1
                if not ui.has_monochrome_layer(tree):
                    add("play_monochrome_icon", rel, 1, "<adaptive-icon> has no <monochrome> layer with a drawable")

        if name == "strings.xml" and (folder == "values" or ui.is_locale_folder(folder)):
            strings_count += 1
            strings_files[os.path.dirname(folder_path)][folder] = (rel, ui.resource_keys(ui.parse_xml(full, rel)))

    if play:
        if not build_subjects:
            add("play_16kb_packaging", ".", 1, "no build.gradle or build.gradle.kts with an android block under --root")
        if not icons and profile != "tv":
            add("play_monochrome_icon", ".", 1, "no <adaptive-icon> found in any mipmap* or drawable* folder")
        check_strings_parity(strings_files, add)
        print(f"checked: {plural(build_files, 'build file')}, {plural(icons, 'adaptive icon')}, {plural(strings_count, 'strings file')}")

    return ui.report("android-ui-standards", profile, violations, baseline_path, write_baseline)


ui.run(TOOL, main)
PY
