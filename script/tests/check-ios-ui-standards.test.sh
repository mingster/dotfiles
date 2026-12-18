#!/usr/bin/env bash
# Hermetic tests for script/check-ios-ui-standards.sh and its shared module script/lib/ui_standards.py.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
checker="$root/script/check-ios-ui-standards.sh"

tmp=$(mktemp -d)
trap 'chmod -R u+rwX "${tmp:?}" 2>/dev/null; rm -rf "${tmp:?}"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; }

assert_eq() {
  local label="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then ok "$label"; else bad "$label (got '$got', want '$want')"; fi
}

assert_contains() {
  local label="$1" hay="$2" needle="$3"
  if printf '%s\n' "$hay" | grep -qF -- "$needle"; then
    ok "$label"
  else
    bad "$label (missing '$needle' in output)"
  fi
}

# 1. Help and bad arguments
out=$(bash "$checker" --help 2>&1); rc=$?
assert_eq "help exits 0" "$rc" 0
assert_contains "help prints Usage" "$out" "Usage: check-ios-ui-standards.sh"

out=$(bash "$checker" --bogus 2>&1); rc=$?
assert_eq "unknown flag exits 2" "$rc" 2

out=$(bash "$checker" --root "$tmp" --profile invalid 2>&1); rc=$?
assert_eq "invalid profile exits 2" "$rc" 2

# 2. Clean SwiftUI project passes
clean="$tmp/clean"
mkdir -p "$clean/Theme" "$clean/Views" "$clean/en.lproj" "$clean/zh-Hant.lproj"
cat >"$clean/Theme/AppTheme.swift" <<'EOF'
import SwiftUI
enum AppTheme {
    static let accent = Color(hex: "#112233")
}
EOF
cat >"$clean/Views/HomeTabView.swift" <<'EOF'
import SwiftUI
struct HomeTabView: View {
    var body: some View {
        TabView {
            Text("home_title")
                .font(.body)
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}
#Preview {
    Text("Preview")
        .font(.system(size: 14))
}
EOF
cat >"$clean/Views/EditItemSheet.swift" <<'EOF'
import SwiftUI
struct EditItemSheet: View {
    @State var name = ""
    var body: some View {
        Form {
            TextField("Name", text: $name)
        }
        .sheet(isPresented: .constant(false)) { EmptyView() }
    }
}
EOF
printf '"greeting" = "Hello";\n' >"$clean/en.lproj/Localizable.strings"
printf '"greeting" = "哈囉";\n' >"$clean/zh-Hant.lproj/Localizable.strings"

out=$(bash "$checker" --root "$clean" --profile mobile --play-compliance 2>&1); rc=$?
assert_eq "clean project passes with 0 violations" "$rc" 0
assert_contains "clean output says PASS" "$out" "PASS ios-ui-standards"

# 3. Positive hits for all mobile rules
dirty="$tmp/dirty"
mkdir -p "$dirty/Views"
cat >"$dirty/Views/HomeTabView.swift" <<'EOF'
import SwiftUI
struct HomeTabView: View {
    var body: some View {
        TabView {
            Text("Welcome")
                .foregroundColor(Color(hex: "#AABBCC"))
                .font(.system(size: 16))
                .navigationBarTitleDisplayMode(.large)
        }
    }
}
EOF
cat >"$dirty/Views/EditProfileSheet.swift" <<'EOF'
import SwiftUI
struct EditProfileSheet: View {
    @State var name = ""
    var body: some View {
        Form {
            TextField("Name", text: $name)
        }
        .popover(isPresented: .constant(true)) { Text("Pick") }
    }
}
EOF

out=$(bash "$checker" --root "$dirty" --profile mobile 2>&1); rc=$?
assert_eq "dirty project fails without baseline" "$rc" 1
assert_contains "flags ios_large_title_root_tab" "$out" "[ios_large_title_root_tab]"
assert_contains "flags ios_popover_on_sheet" "$out" "[ios_popover_on_sheet]"
assert_contains "flags ios_hardcoded_hex_color" "$out" "[ios_hardcoded_hex_color]"
assert_contains "flags ios_fixed_font_size" "$out" "[ios_fixed_font_size]"

# 4. Ratcheting baseline: write -> exact pass -> regression fail -> stale-high fail
base="$tmp/ios-baseline.json"
out=$(bash "$checker" --root "$dirty" --baseline "$base" --write-baseline 2>&1); rc=$?
assert_eq "write-baseline exits 0" "$rc" 0
[ -f "$base" ] && ok "baseline file created" || bad "baseline file missing"

out=$(bash "$checker" --root "$dirty" --baseline "$base" 2>&1); rc=$?
assert_eq "matching baseline passes" "$rc" 0

# Regression: add another hardcoded hex color
printf '\nstruct ExtraView { let c = Color(hex: "#445566") }\n' >>"$dirty/Views/HomeTabView.swift"
out=$(bash "$checker" --root "$dirty" --baseline "$base" 2>&1); rc=$?
assert_eq "regression above baseline fails" "$rc" 1
assert_contains "reports regression" "$out" "FAIL regression: ios_hardcoded_hex_color"

# Stale-high baseline: clean project checked against non-zero baseline must fail ratchet-down
out=$(bash "$checker" --root "$clean" --baseline "$base" 2>&1); rc=$?
assert_eq "stale-high baseline fails ratchet-down" "$rc" 1
assert_contains "reports stale baseline" "$out" "FAIL stale baseline:"

# 5. Profile mobile vs tv
tv="$tmp/tv"
mkdir -p "$tv/Views"
cat >"$tv/Views/ChannelRow.swift" <<'EOF'
import SwiftUI
struct ChannelRow: View {
    var body: some View {
        Text("Row").swipeActions { Button("Delete") {} }
    }
}
EOF
out=$(bash "$checker" --root "$tv" --profile mobile 2>&1); rc=$?
assert_eq "tv touch gesture ignored on mobile profile" "$rc" 0

out=$(bash "$checker" --root "$tv" --profile tv 2>&1); rc=$?
assert_eq "tv touch gesture flagged on tv profile" "$rc" 1
assert_contains "flags ios_tv_touch_only_gesture" "$out" "[ios_tv_touch_only_gesture]"

# Adding focus fallback clears tv rule
cat >"$tv/Views/ChannelRow.swift" <<'EOF'
import SwiftUI
struct ChannelRow: View {
    var body: some View {
        Text("Row").focusable(true).swipeActions { Button("Delete") {} }
    }
}
EOF
out=$(bash "$checker" --root "$tv" --profile tv 2>&1); rc=$?
assert_eq "tv touch gesture with focusable fallback passes" "$rc" 0

# 6. --play-compliance with --config banned_url_patterns and .strings parity
play="$tmp/play"
mkdir -p "$play/Views" "$play/en.lproj" "$play/ja.lproj"
cat >"$play/Views/BillingView.swift" <<'EOF'
import SwiftUI
struct BillingView: View {
    let url = "https://external-pay.example.invalid/checkout"
    var body: some View { Text("Pay") }
}
EOF
printf '"a" = "A";\n"b" = "B";\n' >"$play/en.lproj/Localizable.strings"
printf '"a" = "A";\n' >"$play/ja.lproj/Localizable.strings"
cfg="$tmp/ios-config.json"
cat >"$cfg" <<'EOF'
{
  "banned_url_patterns": ["external-pay\\.example\\.invalid"]
}
EOF

out=$(bash "$checker" --root "$play" --config "$cfg" 2>&1); rc=$?
assert_eq "play rules off without --play-compliance" "$rc" 0

out=$(bash "$checker" --root "$play" --config "$cfg" --play-compliance 2>&1); rc=$?
assert_eq "play rules fail with --play-compliance" "$rc" 1
assert_contains "flags play_banned_url_patterns" "$out" "[play_banned_url_patterns]"
assert_contains "flags play_strings_parity" "$out" "[play_strings_parity]"

# 7. Multi-bundle Localizable.strings parity (mismatch in bundle A not masked by clean bundle B)
multi="$tmp/multi"
mkdir -p "$multi/FeatureA/en.lproj" "$multi/FeatureA/ja.lproj" \
         "$multi/FeatureB/en.lproj" "$multi/FeatureB/ja.lproj"
printf '"a_key" = "A";\n"only_en" = "Only";\n' >"$multi/FeatureA/en.lproj/Localizable.strings"
printf '"a_key" = "A";\n' >"$multi/FeatureA/ja.lproj/Localizable.strings"
printf '"b_key" = "B";\n' >"$multi/FeatureB/en.lproj/Localizable.strings"
printf '"b_key" = "B";\n' >"$multi/FeatureB/ja.lproj/Localizable.strings"

out=$(bash "$checker" --root "$multi" --play-compliance 2>&1); rc=$?
assert_eq "multi-bundle mismatch in FeatureA still fails" "$rc" 1
assert_contains "flags FeatureA play_strings_parity" "$out" "FeatureA/ja.lproj/Localizable.strings"

# 8. Unreadable Swift file fails with exit 2 instead of silently passing
if [ "$(id -u)" -ne 0 ]; then
  unreadable="$tmp/unreadable"
  mkdir -p "$unreadable/Views"
  printf 'import SwiftUI\n' >"$unreadable/Views/Secret.swift"
  chmod 000 "$unreadable/Views/Secret.swift"
  out=$(bash "$checker" --root "$unreadable" 2>&1); rc=$?
  chmod 644 "$unreadable/Views/Secret.swift"
  assert_eq "unreadable swift file exits 2" "$rc" 2
  assert_contains "reports cannot read" "$out" "cannot read"
fi

# 9. v2 contract cases. Each starts from one passing app and changes one thing.
n=0
fresh() {
  n=$((n + 1)); app="$tmp/case$n"
  mkdir -p "$app/Views" "$app/en.lproj" "$app/ja.lproj"
  printf 'import SwiftUI\n' >"$app/Views/Row.swift"
  printf '"a" = "A";\n"b" = "B";\n' >"$app/en.lproj/Localizable.strings"
  printf '"a" = "A";\n"b" = "B";\n' >"$app/ja.lproj/Localizable.strings"
}
swift() { cat >"${app:?}/Views/Row.swift"; }
row="Views/Row.swift"
ja="ja.lproj/Localizable.strings"

# expect <label> <exit> [rule] [path] [extra checker arguments...]
expect() {
  local label="$1" want="$2" rule="${3:-}" path="${4:-}"
  if [ "$#" -ge 4 ]; then shift 4; else shift "$#"; fi
  out=$(bash "$checker" --root "$app" --play-compliance "$@" 2>&1); rc=$?
  if [ "$rc" != "$want" ]; then
    bad "$label (exit $rc, want $want): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"
  elif [ -n "$rule" ] && ! printf '%s\n' "$out" | grep -F -- ": [$rule]" | grep -qF -- "$path:"; then
    bad "$label (no [$rule] at $path): $(printf '%s' "$out" | tail -3 | tr '\n' ' ')"
  else
    ok "$label"
  fi
}

fresh; expect "base app passes" 0

# Evidence must be real code
for evidence in '// .focusable()' 'let s = ".focusable()"' '/* .onMoveCommand(perform: move) */' 'let s = ".onMoveCommand(x)"'; do
  fresh; printf '%s\nlet v = Text(label).swipeActions { }\n' "$evidence" >"$app/$row"
  expect "evidence: tv fallback only as $evidence" 1 ios_tv_touch_only_gesture "$row" --profile tv
done
for evidence in '// relativeTo: .body' '/* ScaledMetric */' '.accessibilityLabel("relativeTo: ScaledMetric")'; do
  fresh; printf 'let v = Text(label).font(.system(size: 12)) %s\n' "$evidence" >"$app/$row"
  expect "evidence: scaled font only as $evidence" 1 ios_fixed_font_size "$row"
done
fresh; swift <<'SWIFT'
let v = Text(label).font(.system(size: size, relativeTo: .body))
SWIFT
expect "evidence: real relativeTo passes" 0
fresh; swift <<'SWIFT'
let c = Color(
    "#AABBCC"
)
SWIFT
expect "evidence: hex literal on the next line" 1 ios_hardcoded_hex_color "$row"
fresh; swift <<'SWIFT'
let c = [Color("brand"), Color("#AABBCC")]
SWIFT
expect "evidence: hex literal after a named color on the same line" 1 ios_hardcoded_hex_color "$row"
fresh; swift <<'SWIFT'
// Color(hex: "#AABBCC")
let a = "Color(hex: 1)"
/* outer /* inner */ Color(hex: 2) */
let b = """
Color(hex: 3)
"""
let c = #"a "quoted" Color(hex: 4)"#
SWIFT
expect "evidence: color only in comments and strings" 0
fresh; swift <<'SWIFT'
let a = "it's \(names["}"] ?? ")") done"
let b = #"raw \#(count) "#
let c = Color(hex: 1)
SWIFT
expect "evidence: code after interpolations and apostrophes" 1 ios_hardcoded_hex_color "$row:3"
# A preview is skipped to the end of its own body, never further.
for preview in '#Preview { Card() }' $'#Preview("a") {\n    Card()\n}' 'struct P: PreviewProvider { static var previews: some View { Card() } }'; do
  fresh; printf '%s\nstruct Real {\n    let c = Color(hex: 1)\n}\n' "$preview" >"$app/$row"
  expect "preview: code after $(printf '%s' "$preview" | tr '\n' ' ') is checked" 1 ios_hardcoded_hex_color "$row"
done
fresh; swift <<'SWIFT'
#Preview(
    "a",
    traits: .fixedLayout(width: 1, height: 1)
) {
    Card(color: Color(hex: 1))
}
struct P: PreviewProvider {
    static var previews: some View {
        Card(color: Color(hex: 2))
    }
}
SWIFT
expect "preview: preview bodies are skipped" 0
for source in 'let a = "open' 'let a = """open' '/* open' 'let a = #"open"'; do
  fresh; printf '%s\n' "$source" >"$app/$row"
  expect "unterminated: $source" 2
  assert_contains "unterminated: names file and line for $source" "$out" "$row:1"
done

# Unbalanced ( ) [ ] { } is malformed source, never a pass.
for source in 'func broken() {' 'let a = f(1' 'let a = b[0' '}' 'let a = 1)' 'let a = 1]' \
  'func a() { f(1] }' 'let a = [1)' 'func a() { ( }' 'let a = "\( [ )"' 'let a = "\( } )"'; do
  fresh; printf '%s\n' "$source" >"$app/$row"
  expect "unbalanced: $source" 2
  assert_contains "unbalanced: names file and line for $source" "$out" "$row:1"
done
fresh; swift <<'SWIFT'
// } ) ] ( [ {
/* { /* ( */ [ */
let a = "} ) ] ( [ {"
let b = """
} ) ] ( [ {
"""
let c = #"\( { "#
let d = ##"} "# ["##
let e = "\"{"
let f = "\\("
let g = "x \(list(")", "}")[0]) y \(run { "]" })"
let h = #"x \#(f("{")) ("#
SWIFT
expect "balanced: brackets in comments and strings are ignored" 0
fresh; swift <<'SWIFT'
func a() {
    let c = Color(hex: 1)
}
SWIFT
expect "balanced: a lint violation still exits 1" 1 ios_hardcoded_hex_color "$row:2"

# LocalizedStringKey with string interpolation looks up "prefix_%@", never the dynamic key (#2650).
fresh; swift <<'SWIFT'
let v = Text(LocalizedStringKey("store_type_\(type)"))
SWIFT
expect "l10n: interpolated LocalizedStringKey literal" 1 swift_interpolated_localized_key "$row:1"
fresh; swift <<'SWIFT'
let v = 1
let w = Text(LocalizedStringKey(#"plan_name_\#(plan)"#))
SWIFT
expect "l10n: interpolated raw LocalizedStringKey literal" 1 swift_interpolated_localized_key "$row:2"
fresh; swift <<'SWIFT'
let w = LocalizedStringKey("""
    rsvp_\(state)
    """)
SWIFT
expect "l10n: interpolated multi line LocalizedStringKey literal" 1 swift_interpolated_localized_key "$row:1"
fresh; swift <<'SWIFT'
let key = "store_type_\(type)"
let v = Text(LocalizedStringKey(key))
let w = Text(LocalizedStringKey("store_type_gym"))
// Text(LocalizedStringKey("foo_\(bar)"))
/* LocalizedStringKey("foo_\(bar)") */
let s = "LocalizedStringKey(\"foo_\(bar)\")"
let t = LocalizedStringKey(names["a_\(b)"] ?? "x")
SWIFT
expect "l10n: key variable, plain literal, comments and strings pass" 0

# Localizable.strings
vstr() { expect "strings: $1" 1 play_strings_parity "$ja"; }
fresh; printf '"a" = "A";\n/*\n"b" = "B";\n*/\n' >"$app/$ja"; vstr "key only inside a multi line comment"
fresh; printf '"a" = "A";\n// "b" = "B";\n' >"$app/$ja"; vstr "key only inside a line comment"
fresh; printf '"a" = "\\"b\\" = \\"B\\";";\n' >"$app/$ja"; vstr "key only inside a value"
fresh; printf '/* note */\n"a" = "https://example.invalid/*";\n"b"\n= "two\nlines"; // done\n' >"$app/$ja"
expect "strings: comments, URLs and multi line values" 0
fresh; printf '"a" = "A";\n"b" = "B";\n' | iconv -f UTF-8 -t UTF-16 >"$app/$ja"
expect "strings: UTF-16 with a BOM" 0
for body in '"a" = "A"' 'a = "A";' '/* /* nested */ */' '/* open'; do
  fresh; printf '%s\n' "$body" >"$app/$ja"
  expect "strings: cannot parse $body" 2
done

# Files, config and baseline
if [ "$(id -u)" -ne 0 ]; then
  for target in "$row" "$ja" Views; do
    fresh; chmod 000 "${app:?}/$target"
    expect "files: mode 000 on $target" 2
  done
  fresh; mkdir -p "$app/Locked"; chmod 000 "$app/Locked"
  printf '{"ignore_paths": ["Locked/"]}\n' >"$tmp/ignore.json"
  expect "files: unreadable folder listed in ignore_paths" 0 "" "" --config "$tmp/ignore.json"
  fresh; kept="$tmp/kept-baseline.json"; printf '{"ios_fixed_font_size": 7}\n' >"$kept"; cp "$kept" "$kept.orig"
  chmod 000 "$app/$row"
  expect "baseline: --write-baseline with an unreadable file" 2 "" "" --baseline "$kept" --write-baseline
  if cmp -s "$kept" "$kept.orig"; then ok "baseline: old file unchanged"; else bad "baseline: old file changed"; fi
else
  echo "skip mode 000 cases (running as root)"
fi
fresh; printf 'let x = "\377"\n' >"$app/$row"; expect "files: .swift that is not UTF-8" 2
for body in '{"banned_url_patterns": "x"}' '{"unknown_key": []}'; do
  fresh; printf '%s\n' "$body" >"$tmp/bad.json"
  expect "config: $body" 2 "" "" --config "$tmp/bad.json"
done
for body in '{"ios_fixed_font_size": -1}' '{"ios_fixed_font_size": "3"}'; do
  fresh; printf '%s\n' "$body" >"$tmp/bad.json"
  expect "baseline: $body" 2 "" "" --baseline "$tmp/bad.json"
done

echo "check-ios-ui-standards.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
