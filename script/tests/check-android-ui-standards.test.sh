#!/usr/bin/env bash
# Hermetic tests for script/check-android-ui-standards.sh.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
checker="$root/script/check-android-ui-standards.sh"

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
assert_contains "help prints Usage" "$out" "Usage: check-android-ui-standards.sh"

out=$(bash "$checker" --bogus 2>&1); rc=$?
assert_eq "unknown flag exits 2" "$rc" 2

out=$(bash "$checker" --root "$tmp" --profile desktop 2>&1); rc=$?
assert_eq "invalid profile exits 2" "$rc" 2

# 2. Clean Android project passes (including --play-compliance)
clean="$tmp/clean"
mkdir -p "$clean/app/src/main/java/com/example/ui/theme" \
         "$clean/app/src/main/res/mipmap-anydpi-v26" \
         "$clean/app/src/main/res/values" \
         "$clean/app/src/main/res/values-zh-rTW"

cat >"$clean/app/build.gradle.kts" <<'EOF'
android {
    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}
EOF
cat >"$clean/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml" <<'EOF'
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@drawable/ic_bg"/>
    <foreground android:drawable="@drawable/ic_fg"/>
    <monochrome android:drawable="@drawable/ic_mono"/>
</adaptive-icon>
EOF
cat >"$clean/app/src/main/res/values/strings.xml" <<'EOF'
<resources>
    <string name="app_name">Sample</string>
    <string name="ok">OK</string>
    <string name="brand_id" translatable="false">sample-id</string>
</resources>
EOF
cat >"$clean/app/src/main/res/values-zh-rTW/strings.xml" <<'EOF'
<resources>
    <string name="app_name">範例</string>
    <string name="ok">確定</string>
</resources>
EOF
cat >"$clean/app/src/main/java/com/example/ui/theme/AppTheme.kt" <<'EOF'
package com.example.ui.theme
val BrandPrimary = Color(0xFF112233)
EOF
cat >"$clean/app/src/main/java/com/example/ui/HomeScreen.kt" <<'EOF'
package com.example.ui

@Composable
fun HomeScreen(onAction: () -> Unit) {
    Text(stringResource(R.string.app_name), fontSize = 14.sp)
    IconButton(onClick = onAction, modifier = Modifier.size(48.dp)) {
        Icon(Icons.Default.Home, contentDescription = stringResource(R.string.ok))
    }
    val result = runCatching {
        doWork()
    }.onFailure { e ->
        if (e is CancellationException) throw e
    }
}

@Preview
@Composable
fun HomeScreenPreview() {
    Text("Preview Only")
}
EOF

out=$(bash "$checker" --root "$clean" --profile mobile --play-compliance 2>&1); rc=$?
assert_eq "clean android project passes" "$rc" 0
assert_contains "clean output says PASS" "$out" "PASS android-ui-standards"

# 3. Positive hits for every Core rule
dirty="$tmp/dirty"
mkdir -p "$dirty/app/src/main/java/com/example/ui"
cat >"$dirty/app/src/main/java/com/example/ui/BadScreen.kt" <<'EOF'
package com.example.ui

@Composable
fun BadScreen(onTap: () -> Unit) {
    val badColor = Color(0xFFAA1122)
    Text("Hardcoded Title", fontSize = 9.sp)
    Text(stringResource(R.string.ok), fontSize = 14.dp)
    IconButton(onClick = onTap, modifier = Modifier.size(32.dp)) {
        Icon(Icons.Default.Close, contentDescription = null)
    }
    Icon(Icons.Default.Info)
    runCatching {
        fetchData()
    }
    GlobalScope.launch {
        sync()
    }
    AlertDialog(
        onDismissRequest = {},
        confirmButton = {
            ModalBottomSheet(onDismissRequest = {}) {}
        }
    )
}
EOF

out=$(bash "$checker" --root "$dirty" --profile mobile 2>&1); rc=$?
assert_eq "dirty android project fails" "$rc" 1
assert_contains "flags android_hardcoded_color" "$out" "[android_hardcoded_color]"
assert_contains "flags android_hardcoded_text" "$out" "[android_hardcoded_text]"
assert_contains "flags android_missing_content_description" "$out" "[android_missing_content_description]"
assert_contains "flags android_small_touch_target" "$out" "[android_small_touch_target]"
assert_contains "flags android_small_or_dp_font_size" "$out" "[android_small_or_dp_font_size]"
assert_contains "flags android_runcatching_cancellation" "$out" "[android_runcatching_cancellation]"
assert_contains "flags android_global_scope" "$out" "[android_global_scope]"
assert_contains "flags android_nested_modal" "$out" "[android_nested_modal]"

# 4. Ratcheting baseline: write -> exact pass -> regression fail -> stale-high fail
base="$tmp/android-baseline.json"
out=$(bash "$checker" --root "$dirty" --baseline "$base" --write-baseline 2>&1); rc=$?
assert_eq "write-baseline exits 0" "$rc" 0
[ -f "$base" ] && ok "baseline file created" || bad "baseline file missing"

out=$(bash "$checker" --root "$dirty" --baseline "$base" 2>&1); rc=$?
assert_eq "matching baseline passes" "$rc" 0

# Regression: add another GlobalScope.launch
printf '\nfun extra() { GlobalScope.launch {} }\n' >>"$dirty/app/src/main/java/com/example/ui/BadScreen.kt"
out=$(bash "$checker" --root "$dirty" --baseline "$base" 2>&1); rc=$?
assert_eq "regression above baseline fails" "$rc" 1
assert_contains "reports regression" "$out" "FAIL regression: android_global_scope"

# Stale-high baseline: clean project against dirty baseline fails ratchet-down
out=$(bash "$checker" --root "$clean" --baseline "$base" 2>&1); rc=$?
assert_eq "stale-high baseline fails ratchet-down" "$rc" 1
assert_contains "reports stale baseline" "$out" "FAIL stale baseline:"

# 5. Profile mobile vs tv
tv="$tmp/tv"
mkdir -p "$tv/app/src/main/java/com/example/tv"
cat >"$tv/app/src/main/java/com/example/tv/TvRow.kt" <<'EOF'
package com.example.tv
@Composable
fun TvRow() {
    SwipeToDismissBox(state = state) {}
}
EOF

out=$(bash "$checker" --root "$tv" --profile mobile 2>&1); rc=$?
assert_eq "tv touch gesture ignored on mobile profile" "$rc" 0

out=$(bash "$checker" --root "$tv" --profile tv 2>&1); rc=$?
assert_eq "tv touch gesture flagged on tv profile" "$rc" 1
assert_contains "flags android_tv_touch_only_gesture" "$out" "[android_tv_touch_only_gesture]"

# Adding onKeyEvent D-pad fallback passes on tv profile
cat >"$tv/app/src/main/java/com/example/tv/TvRow.kt" <<'EOF'
package com.example.tv
@Composable
fun TvRow() {
    Box(modifier = Modifier.onKeyEvent { false }) {
        SwipeToDismissBox(state = state) {}
    }
}
EOF
out=$(bash "$checker" --root "$tv" --profile tv 2>&1); rc=$?
assert_eq "tv touch gesture with D-pad fallback passes" "$rc" 0

# 6. --play-compliance positive hits
play="$tmp/play"
mkdir -p "$play/app/src/main/java/com/example/pay" \
         "$play/app/src/main/res/mipmap-anydpi-v26" \
         "$play/app/src/main/res/values" \
         "$play/app/src/main/res/values-ja"

cat >"$play/app/build.gradle.kts" <<'EOF'
android {
    compileSdk = 35
}
EOF
cat >"$play/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml" <<'EOF'
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
    <background android:drawable="@drawable/ic_bg"/>
    <foreground android:drawable="@drawable/ic_fg"/>
</adaptive-icon>
EOF
cat >"$play/app/src/main/res/values/strings.xml" <<'EOF'
<resources>
    <string name="app_name">Sample</string>
    <string name="subscribe">Subscribe</string>
</resources>
EOF
cat >"$play/app/src/main/res/values-ja/strings.xml" <<'EOF'
<resources>
    <string name="app_name">サンプル</string>
    <string name="orphan_key">余分</string>
</resources>
EOF
cat >"$play/app/src/main/java/com/example/pay/Checkout.kt" <<'EOF'
package com.example.pay
const val CHECKOUT_URL = "https://external-pay.example.invalid/buy"
EOF
cfg="$tmp/android-config.json"
cat >"$cfg" <<'EOF'
{
  "banned_url_patterns": ["external-pay\\.example\\.invalid"]
}
EOF

out=$(bash "$checker" --root "$play" --config "$cfg" 2>&1); rc=$?
assert_eq "play compliance rules off without --play-compliance" "$rc" 0

out=$(bash "$checker" --root "$play" --config "$cfg" --play-compliance 2>&1); rc=$?
assert_eq "play compliance rules fail with --play-compliance" "$rc" 1
assert_contains "flags play_16kb_packaging" "$out" "[play_16kb_packaging]"
assert_contains "flags play_monochrome_icon" "$out" "[play_monochrome_icon]"
assert_contains "flags play_strings_parity" "$out" "[play_strings_parity]"
assert_contains "flags play_banned_url_patterns" "$out" "[play_banned_url_patterns]"

# 7. Commented-out useLegacyPackaging = false must NOT satisfy play_16kb_packaging
commented="$tmp/commented"
mkdir -p "$commented/app"
cat >"$commented/app/build.gradle.kts" <<'EOF'
android {
    packaging {
        jniLibs {
            // useLegacyPackaging = false
            /* useLegacyPackaging = false */
        }
    }
}
EOF
out=$(bash "$checker" --root "$commented" --play-compliance 2>&1); rc=$?
assert_eq "commented-out useLegacyPackaging still fails" "$rc" 1
assert_contains "flags play_16kb_packaging on commented setting" "$out" "[play_16kb_packaging]"

# 8. Multi-module strings.xml parity (mismatch in module-a not masked by clean module-b)
multi="$tmp/multi"
mkdir -p "$multi/module-a/src/main/res/values" "$multi/module-a/src/main/res/values-ja" \
         "$multi/module-b/src/main/res/values" "$multi/module-b/src/main/res/values-ja"
cat >"$multi/module-a/src/main/res/values/strings.xml" <<'EOF'
<resources>
    <string name="a_only">Only A</string>
    <string name="missing_in_ja">Missing</string>
</resources>
EOF
cat >"$multi/module-a/src/main/res/values-ja/strings.xml" <<'EOF'
<resources>
    <string name="a_only">A のみ</string>
</resources>
EOF
cat >"$multi/module-b/src/main/res/values/strings.xml" <<'EOF'
<resources>
    <string name="b_ok">OK</string>
</resources>
EOF
cat >"$multi/module-b/src/main/res/values-ja/strings.xml" <<'EOF'
<resources>
    <string name="b_ok">OK</string>
</resources>
EOF
out=$(bash "$checker" --root "$multi" --play-compliance 2>&1); rc=$?
assert_eq "multi-module mismatch in module-a still fails" "$rc" 1
assert_contains "flags module-a play_strings_parity" "$out" "module-a/src/main/res/values-ja/strings.xml"

# 9. Unreadable build.gradle.kts fails loudly with exit 2 instead of silently passing
if [ "$(id -u)" -ne 0 ]; then
  unreadable="$tmp/unreadable"
  mkdir -p "$unreadable/app"
  printf 'android { compileSdk = 35 }\n' >"$unreadable/app/build.gradle.kts"
  chmod 000 "$unreadable/app/build.gradle.kts"
  out=$(bash "$checker" --root "$unreadable" --play-compliance 2>&1); rc=$?
  chmod 644 "$unreadable/app/build.gradle.kts"
  assert_eq "unreadable gradle file exits 2" "$rc" 2
  assert_contains "reports cannot read" "$out" "cannot read"
fi

echo "check-android-ui-standards.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
