#!/usr/bin/env bash
# Hermetic tests for script/check-ios-ui-standards.sh.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
checker="$root/script/check-ios-ui-standards.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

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

echo "check-ios-ui-standards.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
