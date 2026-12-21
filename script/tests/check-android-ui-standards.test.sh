#!/usr/bin/env bash
# Hermetic tests for script/check-android-ui-standards.sh and its shared module script/lib/ui_standards.py.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd -P)
checker="$root/script/check-android-ui-standards.sh"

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
mkdir -p "$commented/app/src/main/res/mipmap-anydpi-v26"
cp "$clean/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml" "$commented/app/src/main/res/mipmap-anydpi-v26/"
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
         "$multi/module-b/src/main/res/values" "$multi/module-b/src/main/res/values-ja" \
         "$multi/module-a/src/main/res/mipmap-anydpi-v26"
cp "$clean/app/build.gradle.kts" "$multi/module-a/"
cp "$clean/app/src/main/res/mipmap-anydpi-v26/ic_launcher.xml" "$multi/module-a/src/main/res/mipmap-anydpi-v26/"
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

# 10. v2 contract cases. Each starts from one complete, passing app and changes one thing.
base_app="$tmp/base-app"
res="app/src/main/res"
icon="$res/mipmap-anydpi-v26/ic_launcher.xml"
java="app/src/main/java/com/example"
main="$java/Main.kt"
bk="app/build.gradle.kts"
ja="$res/values-ja/strings.xml"
mkdir -p "$base_app/$res/mipmap-anydpi-v26" "$base_app/$res/values" "$base_app/$res/values-ja" "$base_app/$java"
cat >"$base_app/$bk" <<'KTS'
android {
    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}
KTS
cp "$clean/$icon" "$base_app/$icon"
cat >"$base_app/$res/values/strings.xml" <<'XML'
<resources>
    <string name="app_name">Sample</string>
    <string name="id" translatable="false">sample-id</string>
    <plurals name="items"><item quantity="other">%d items</item></plurals>
    <string-array name="sizes"><item>S</item></string-array>
</resources>
XML
cat >"$base_app/$ja" <<'XML'
<resources>
    <string name="app_name">サンプル</string>
    <plurals name="items"><item quantity="other">%d 件</item></plurals>
    <string-array name="sizes"><item>小</item></string-array>
</resources>
XML
printf 'package com.example\nfun main() {}\n' >"$base_app/$main"

n=0
fresh() { n=$((n + 1)); app="$tmp/case$n"; cp -R "$base_app" "$app"; }
gradle() { cat >"${app:?}/$bk"; }
groovy() { rm "${app:?}/${bk:?}"; cat >"${app:?}/app/build.gradle"; }
kotlin() { cat >"${app:?}/$main"; }
# Rewrite one file of the current app with a sed script.
change() { sed "$2" "${app:?}/$1" >"$tmp/changed" && cp "$tmp/changed" "${app:?}/$1"; }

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
assert_contains "prints what was read" "$out" "checked: 1 build file, 1 adaptive icon, 2 strings files"

# 16 KB packaging: accepted forms
fresh; expect "16kb: nested blocks" 0
fresh; gradle <<'KTS'
android.packaging.jniLibs.useLegacyPackaging = false
KTS
expect "16kb: fully dotted" 0
fresh; gradle <<'KTS'
android {
    packaging.jniLibs.useLegacyPackaging = false
}
KTS
expect "16kb: dotted inside android" 0
fresh; groovy <<'GROOVY'
android {
    packagingOptions {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}
GROOVY
expect "16kb: Groovy packagingOptions" 0
fresh; gradle <<'KTS'
android {
    packaging {
        resources { excludes += "/META-INF/*" }
        jniLibs { useLegacyPackaging = false }
    }
}
/* trailing comment */
KTS
expect "16kb: earlier /META-INF/* string" 0
fresh; gradle <<'KTS'
android {
    namespace = "{"
    packaging { jniLibs { useLegacyPackaging = false } }
}
KTS
expect "16kb: unmatched brace in a string" 0
fresh; gradle <<'KTS'
android {
    namespace = "https://example.invalid"; packaging { jniLibs { useLegacyPackaging = false } }
}
KTS
expect "16kb: https string earlier on the same line" 0

# 16 KB packaging: violations
v16() { expect "16kb: $1" 1 play_16kb_packaging "${2:-$bk}"; }
# Put stdin inside android { packaging { jniLibs { } } } of a fresh app.
inside_jnilibs() {
  fresh
  { printf 'android {\n  packaging {\n    jniLibs {\n'; cat; printf '    }\n  }\n}\n'; } >"${app:?}/$bk"
}
inside_jnilibs </dev/null; v16 "setting missing"
inside_jnilibs <<'KTS'
// useLegacyPackaging = false
KTS
v16 "in a line comment"
inside_jnilibs <<'KTS'
/*
useLegacyPackaging = false
*/
KTS
v16 "in a block comment"
inside_jnilibs <<'KTS'
/* outer /* inner */
useLegacyPackaging = false
*/
KTS
v16 "in a nested comment"
inside_jnilibs <<'KTS'
val note = "useLegacyPackaging = false"
KTS
v16 "in a string"
inside_jnilibs <<'KTS'
val note = """
useLegacyPackaging = false
"""
KTS
v16 "in a raw string"
fresh; gradle <<'KTS'
android { useLegacyPackaging = false }
KTS
v16 "directly in android"
fresh; gradle <<'KTS'
android { packaging { useLegacyPackaging = false } }
KTS
v16 "directly in packaging"
fresh; gradle <<'KTS'
android { packaging { dex { useLegacyPackaging = false } } }
KTS
v16 "in packaging.dex"
fresh; gradle <<'KTS'
android { splits { jniLibs { useLegacyPackaging = false } } }
KTS
v16 "jniLibs under another block"
fresh; gradle <<'KTS'
android { compileSdk = 35 }
packaging { jniLibs { useLegacyPackaging = false } }
KTS
v16 "packaging outside android"
fresh; gradle <<'KTS'
android {
    packaging { jniLibs { useLegacyPackaging = true } }
    other { useLegacyPackaging = false }
}
KTS
v16 "true in the right place, false elsewhere"
inside_jnilibs <<'KTS'
useLegacyPackaging = false
useLegacyPackaging = true
KTS
v16 "false then true"
inside_jnilibs <<'KTS'
useLegacyPackaging = falseFlag
KTS
v16 "falseFlag"
inside_jnilibs <<'KTS'
useLegacyPackaging = false || legacy
KTS
v16 "false || x"
inside_jnilibs <<'KTS'
useLegacyPackaging = false
    || legacy
KTS
v16 "operator on the next line"
inside_jnilibs <<'KTS'
useLegacyPackaging = false
    != true
KTS
v16 "!= operator on the next line"
inside_jnilibs <<'KTS'
useLegacyPackaging = false
    == false
KTS
v16 "== operator on the next line"
inside_jnilibs <<'KTS'
useLegacyPackaging.set(false)
KTS
v16 ".set(false)"
inside_jnilibs <<'KTS'
if (legacy) useLegacyPackaging = false
KTS
v16 "conditional on one line"
inside_jnilibs <<'KTS'
useLegacyPackaging = false
if (legacy) {
    useLegacyPackaging = true
}
KTS
v16 "false then if block override inside jniLibs"
fresh; gradle <<'KTS'
android {
    packaging { jniLibs { useLegacyPackaging = false } }
    if (legacy) {
        packaging { jniLibs { useLegacyPackaging = true } }
    }
}
KTS
v16 "false then if block override wrapping packaging"
fresh; groovy <<'GROOVY'
android {
    packagingOptions {
        jniLibs {
            useLegacyPackaging = false
            if (legacy) {
                useLegacyPackaging true
            }
        }
    }
}
GROOVY
v16 "Groovy false then if block override" "app/build.gradle"
inside_jnilibs <<'KTS'
useLegacyPackaging = false
if (a) {
    keepDebugSymbols.add("*.so")
} else {
    useLegacyPackaging = true
}
KTS
v16 "false then else block override"
fresh; groovy <<'GROOVY'
android {
    packagingOptions {
        jniLibs {
            useLegacyPackaging = false
            if (legacy) useLegacyPackaging true
        }
    }
}
GROOVY
v16 "Groovy false then one-line if override" "app/build.gradle"
inside_jnilibs <<'KTS'
useLegacyPackaging = false
if (legacy) useLegacyPackaging.set(true)
KTS
v16 "Kotlin false then one-line if .set(true) override"
fresh; gradle <<'KTS'
android {
    if (release) {
        packaging { jniLibs { useLegacyPackaging = false } }
    }
}
KTS
v16 "inside an if block"
fresh; mkdir -p "$app/lib"; printf 'android { compileSdk = 35 }\n' >"$app/lib/build.gradle.kts"
v16 "second module without it" "lib/build.gradle.kts"
fresh; gradle <<'KTS'
plugins { id("java-library") }
KTS
v16 "no android block anywhere" "."

# 16 KB packaging: cannot verify
fresh; gradle <<'KTS'
android {
    packaging { jniLibs { useLegacyPackaging = false } }
KTS
expect "16kb: unclosed brace" 2
fresh; gradle <<'KTS'
android { packaging { jniLibs { useLegacyPackaging = false } } }
/* never closed
KTS
expect "16kb: unterminated comment" 2
fresh; groovy <<'GROOVY'
def pattern = /useLegacyPackaging = false/
android { packagingOptions { jniLibs { useLegacyPackaging = false } } }
GROOVY
expect "16kb: Groovy slashy string" 2
fresh; groovy <<'GROOVY'
def pattern = $/useLegacyPackaging = false/$
android { packagingOptions { jniLibs { useLegacyPackaging = false } } }
GROOVY
expect "16kb: Groovy dollar slashy string" 2

# Groovy "/": division only after a number, ")", "]" or a name that is not a keyword.
good='android { packagingOptions { jniLibs { useLegacyPackaging = false } } }'
hidden='packaging { jniLibs { useLegacyPackaging = false } }'

# slashy <label> <line of the "/">, with the build file on stdin.
slashy() {
  fresh; groovy
  expect "slashy: $1" 2
  assert_contains "slashy: $1 names the cause and line" "$out" "unsupported Groovy slashy string at app/build.gradle:$2"
}
slashy "after return (Review 2)" 1 <<GROOVY
android { return /
$hidden
/ }
GROOVY
for before in 'x =' 'f(' 'x = [' 'f(a,' 'x = {' 'if (true) {}' 'x = [k:' 'x = a +' 'x = a &&' 'x = a in' \
  'case' 'throw' 'assert' 'else' 'x = true' 'x = null' "'a'" 'return'; do
  slashy "after $before" 1 <<GROOVY
$before /
$hidden
/
GROOVY
done
slashy "at the start of a line" 2 <<GROOVY
x = total
/
$hidden
/
GROOVY
slashy "at the start of the file" 1 <<GROOVY
/
$hidden
/
GROOVY
slashy "after = and a comment" 1 <<GROOVY
def x = /* c */ /
$hidden
/
GROOVY
slashy "after = and a two line comment" 2 <<GROOVY
x = /* line one
*/ /
$hidden
/
GROOVY
slashy "after a name and a two line comment" 2 <<GROOVY
x = total /* line one
*/ / 2
$good
GROOVY
slashy "after a name and a line comment" 2 <<GROOVY
x = total // c
/ 2
$good
GROOVY
fresh; printf 'x = total // c\r/ 2\n%s\n' "$good" | groovy
expect "slashy: after a lone carriage return" 2
slashy "inside an interpolation" 1 <<GROOVY
x = "\${ return /
$hidden
/ }"
GROOVY

for division in 'compileSdk 68 / 2' 'x = 1.5f / 2' 'x = 0x1F / 2' 'x = 10L / 2' 'x = total / 2' \
  'x = foo.bar / 2' 'x = x1 / 2' 'x = size() / 2' 'x = list[0] / 2' 'x /= 2' 'x = a / /* c */ b' \
  'x = "${total / 2}"' '// a / in a line comment' '/* a / in a block comment */'; do
  fresh; printf '%s\n%s\n' "$division" "$good" | groovy
  expect "division: $division" 0
done
# Deliberate: GroovyLexer.g4 (isSlashyForbidden, regexCheckTypes) reads "/" after an identifier
# as division, so the contents are scanned as code. Such a file does not compile in Gradle.
fresh; groovy <<GROOVY
android {
println /
$hidden
name/
}
GROOVY
expect "division: println /.../ is division to Groovy too" 0

# Adaptive icon
adaptive() {
  { echo '<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">'; cat; echo '</adaptive-icon>'; } >"${app:?}/$icon"
}
vicon() { expect "icon: $1" 1 play_monochrome_icon "${2:-$icon}"; }
fresh; expect "icon: monochrome with a drawable" 0
fresh; adaptive <<'XML'
<monochrome><vector android:width="24dp"/></monochrome>
XML
expect "icon: monochrome with an inline child" 0
fresh
{ echo '<?xml version="1.0" encoding="UTF-16"?>'; cat "$base_app/$icon"; } | iconv -f UTF-8 -t UTF-16 >"$app/$icon"
expect "icon: UTF-16 file with its declaration" 0
printf '{"banned_url_patterns": ["external-pay"]}\n' >"$tmp/banned.json"
expect "icon: UTF-16 file with a banned pattern search" 0 "" "" --config "$tmp/banned.json"
fresh; mkdir -p "$app/$res/drawable"
printf '<!-- <adaptive-icon> -->\n<vector/>\n' >"$app/$res/drawable/shape.xml"
expect "icon: <adaptive-icon only in a comment of another drawable" 0
fresh; adaptive <<'XML'
<foreground android:drawable="@drawable/fg"/>
XML
vicon "monochrome missing"
fresh; adaptive <<'XML'
<!-- <monochrome android:drawable="@drawable/mono"/> -->
XML
vicon "monochrome commented out"
fresh; adaptive <<'XML'
<monochrome/>
XML
vicon "monochrome with no drawable"
fresh; adaptive <<'XML'
<foreground><monochrome android:drawable="@drawable/mono"/></foreground>
XML
vicon "monochrome nested inside another element"
fresh; rm "${app:?}/${icon:?}"; vicon "no adaptive icon on mobile" "."
expect "icon: no adaptive icon on tv" 0 "" "" --profile tv
fresh; printf '<adaptive-icon>\n' >"$app/$icon"; expect "icon: malformed XML" 2

# strings.xml parity
vstr() { expect "strings: $1" 1 play_strings_parity "${2:-$ja}"; }
for folder in values-night values-car values-v31 values-land values-mcc310; do
  fresh; mkdir -p "$app/$res/$folder"
  printf '<resources><string name="only_here">x</string></resources>\n' >"$app/$res/$folder/strings.xml"
  expect "strings: extra key in $folder is not a locale" 0
done
for folder in values-b+sr+Latn values-mcc310-fr values-fil; do
  fresh; mkdir -p "$app/$res/$folder"
  printf '<resources/>\n' >"$app/$res/$folder/strings.xml"
  vstr "$folder is a locale" "$res/$folder/strings.xml"
done
fresh; expect "strings: translatable=false key only in values" 0
fresh; change "$ja" '/app_name/d'; vstr "key missing"
fresh; change "$ja" 's|<resources>|<resources><string name="orphan">x</string>|'; vstr "extra key"
fresh; change "$ja" 's|.*app_name.*|<!-- <string name="app_name">x</string> -->|'; vstr "key commented out in the locale"
fresh; change "$ja" '/<plurals/d'; vstr "plurals missing"
fresh; change "$ja" '/<string-array/d'; vstr "string-array missing"
fresh; rm "${app:?}/${res:?}/values/strings.xml"; vstr "locale with no values"
for broken in alpha omega; do
  fresh
  for module in alpha omega; do mkdir -p "$app/$module/src/main"; cp -R "$base_app/$res" "$app/$module/src/main/res"; done
  change "$broken/src/main/res/values-ja/strings.xml" '/app_name/d'
  vstr "two modules, mismatch in $broken only" "$broken/src/main/res/values-ja/strings.xml"
  assert_eq "strings: only $broken is reported" "$(printf '%s\n' "$out" | grep -c '\[play_strings_parity\]')" 1
done
fresh; printf '<resources>\n' >"$app/$ja"; expect "strings: malformed XML" 2

# Files that cannot be read
if [ "$(id -u)" -ne 0 ]; then
  for target in "$bk" "$icon" "$res/values/strings.xml" "$main" "$res/values-ja"; do
    fresh; chmod 000 "${app:?}/$target"
    expect "files: mode 000 on $target" 2
    assert_contains "files: names $target" "$out" "$(basename "$target")"
  done
  fresh; mkdir -p "$app/locked"; chmod 000 "$app/locked"
  printf '{"ignore_paths": ["locked/"]}\n' >"$tmp/ignore.json"
  expect "files: unreadable folder listed in ignore_paths" 0 "" "" --config "$tmp/ignore.json"

  fresh; kept="$tmp/kept-baseline.json"; printf '{"android_global_scope": 7}\n' >"$kept"; cp "$kept" "$kept.orig"
  chmod 000 "$app/$main"
  expect "baseline: --write-baseline with an unreadable file" 2 "" "" --baseline "$kept" --write-baseline
  if cmp -s "$kept" "$kept.orig"; then ok "baseline: old file unchanged"; else bad "baseline: old file changed"; fi
else
  echo "skip mode 000 cases (running as root)"
fi
fresh; rm "${app:?}/${ja:?}"; ln -s /nonexistent "$app/$ja"
expect "files: dangling strings.xml link" 2
fresh; printf 'val x = "\377\376"\n' >"$app/$main"; expect "files: .kt that is not UTF-8" 2
fresh; printf '\357\273\277package com.example\n' >"$app/$main"; expect "files: .kt with a BOM" 0
fresh; mkdir -p "$tmp/elsewhere"; ln -s "$tmp/elsewhere" "$app/linked"
expect "files: symlinked folder is not followed" 0
assert_contains "files: symlinked folder prints a note" "$out" "note: symlinked folder not followed: linked"

# Config and baseline validation
for body in '{"banned_url_patterns": "x"}' '{"unknown_key": []}' '{"ignore_paths": [1]}' '{"banned_url_patterns": ["("]}' '[]' '{'; do
  fresh; printf '%s\n' "$body" >"$tmp/bad.json"
  expect "config: $body" 2 "" "" --config "$tmp/bad.json"
done
for body in '{"android_global_scope": -1}' '{"android_global_scope": "3"}' '{"android_global_scope": 1.5}' '{"android_global_scope": true}' '[]'; do
  fresh; printf '%s\n' "$body" >"$tmp/bad.json"
  expect "baseline: $body" 2 "" "" --baseline "$tmp/bad.json"
done
fresh; bad_base_dir="$tmp/baseline-as-dir"; mkdir -p "$bad_base_dir"
expect "baseline: --write-baseline to a directory exits 2" 2 "" "" --baseline "$bad_base_dir" --write-baseline
if ls "$tmp"/baseline-as-dir.tmp.* >/dev/null 2>&1; then
  bad "baseline: temp file left behind after failed replace"
else
  ok "baseline: temp file removed after failed replace"
fi

# Evidence must be real code
fresh; kotlin <<'KT'
fun a() { Icon(image /* contentDescription = "x" */) }
KT
expect "evidence: contentDescription only in a comment" 1 android_missing_content_description "$main"
fresh; kotlin <<'KT'
fun a() { Icon(load("contentDescription = x")) }
KT
expect "evidence: contentDescription only in a string" 1 android_missing_content_description "$main"
fresh
{ echo 'fun a() { Icon('; for i in $(seq 1 30); do echo "  p$i = $i,"; done; echo '  contentDescription = label) }'; } >"$app/$main"
expect "evidence: contentDescription past 20 lines" 0
fresh; kotlin <<'KT'
fun a() { Icon(image
KT
expect "evidence: Icon call never closed" 2
fresh; kotlin <<'KT'
fun a() {
    runCatching { work() } // CancellationException
}
KT
expect "evidence: CancellationException only in a comment" 1 android_runcatching_cancellation "$main"
fresh; kotlin <<'KT'
fun a() {
    runCatching { work() }.onFailure { log("CancellationException") }
}
KT
expect "evidence: CancellationException only in a string" 1 android_runcatching_cancellation "$main"
fresh; kotlin <<'KT'
fun a() {
    runCatching { first() }
    runCatching { second() }.onFailure { if (it is CancellationException) throw it }
}
KT
expect "evidence: guard of the next runCatching does not count" 1 android_runcatching_cancellation "$main:2"
for evidence in '// onKeyEvent' 'val s = "onKeyEvent"'; do
  fresh; printf 'fun a() {\n    %s\n    SwipeToDismissBox(state) {}\n}\n' "$evidence" >"$app/$main"
  expect "evidence: tv fallback only as $evidence" 1 android_tv_touch_only_gesture "$main" --profile tv
done
fresh; kotlin <<'KT'
/*
GlobalScope.launch {}
*/
KT
expect "evidence: GlobalScope only in a block comment" 0
fresh; kotlin <<'KT'
val a = "GlobalScope.launch {}"
val b = """
GlobalScope.launch {}
"""
KT
expect "evidence: GlobalScope only in a string" 0
fresh; kotlin <<'KT'
fun `doesn't crash`() {
    GlobalScope.launch {}
}
KT
expect "evidence: backtick name with an apostrophe" 1 android_global_scope "$main"
fresh; kotlin <<'KT'
val a = "x ${map["}"]} y ${'"'}"
fun b() { GlobalScope.launch {} }
KT
expect "evidence: code after nested string interpolation" 1 android_global_scope "$main"
fresh; kotlin <<'KT'
fun a() {
    Text(
        "Hello"
    )
}
KT
expect "evidence: Text( with its string on the next line" 1 android_hardcoded_text "$main"
fresh; kotlin <<'KT'
@Composable
fun Screen(onTap: () -> Unit) {
    IconButton(onClick = onTap) { Icon(Icons.Default.Close, contentDescription = "Close") }
    Icon(Icons.Default.Info, contentDescription = null)
}
KT
expect "iconbutton: single-line IconButton does not taint later decorative Icon" 0
fresh; kotlin <<'KT'
@Composable
fun Screen() {
    IconButton(
        onClick = {
            doWork()
        }
    ) {
        Icon(Icons.Default.Close, contentDescription = null)
    }
}
KT
expect "iconbutton: multi-line onClick lambda still catches null contentDescription in content block" 1 android_missing_content_description "$main"
fresh; kotlin <<'KT'
@Composable
fun Screen(onTap: () -> Unit) {
    IconButton(onClick = onTap, content = { Icon(Icons.Default.Close, contentDescription = null) })
}
KT
expect "iconbutton: named content lambda catches null contentDescription" 1 android_missing_content_description "$main"
fresh; kotlin <<'KT'
@Composable
fun Screen(onTap: () -> Unit) {
    Row { IconButton(onClick = onTap) { Icon(Icons.Default.Close, contentDescription = "Close") }; Icon(Icons.Default.Info, contentDescription = null) }
}
KT
expect "iconbutton: same-line IconButton does not taint following decorative Icon" 0
fresh; kotlin <<'KT'
@Composable
fun Screen() {
    Row { Text("1"); Text("Hardcoded") }
}
KT
expect "multi-call: second Text on the same line is checked" 1 android_hardcoded_text "$main"
fresh; kotlin <<'KT'
@Composable
fun Screen() {
    Row { Icon(Icons.Default.Home, contentDescription = "Home"); Icon(Icons.Default.Close) }
}
KT
expect "multi-call: second Icon on the same line is checked" 1 android_missing_content_description "$main"
# A preview is skipped to the end of its own body, never further.
for preview in '@Preview fun P() = Card()' $'@Preview\n@Composable\nfun P() = Card()' \
  $'@Preview(name = "a")\nfun P(): Unit =\n    Theme {\n        Card()\n    }' '@Preview fun P() { Card() }' \
  '@Preview annotation class Phone'; do
  fresh; printf '%s\nfun real() {\n    GlobalScope.launch {}\n}\n' "$preview" >"$app/$main"
  expect "preview: code after $(printf '%s' "$preview" | tr '\n' ' ') is checked" 1 android_global_scope "$main"
done
fresh; kotlin <<'KT'
@Preview(showBackground = true)
@Composable
private fun P() =
    Theme {
        Text("Preview only")
    }

@Preview
@Composable
fun Q(name: String = "x") {
    Text("Preview only")
}

@Preview fun R() = Text("Preview only")
KT
expect "preview: preview bodies are skipped" 0
# Review 1 and the grill: an expression body or no body at all must not swallow the next function.
work='fun work() { GlobalScope.launch {} }'
for preview in '@Preview fun P() = Text("x")' $'@Preview\nfun P() =\n    Box()\n        .padding(4.dp)' \
  $'interface I {\n    @Preview fun P()\n}' '@Preview @Composable fun P(): Unit = Text("x")' \
  $'@Preview\nfun P()\n{\n}'; do
  fresh; printf '%s\n%s\n' "$preview" "$work" >"$app/$main"
  expect "preview: work after $(printf '%s' "$preview" | tr '\n' ' ') is checked" 1 android_global_scope "$main"
done
fresh; kotlin <<'KT'
interface I {
    @Preview fun P()
    fun work() {
        GlobalScope.launch {}
    }
}
KT
expect "preview: bodiless preview in an interface skips nothing" 1 android_global_scope "$main"
fresh; kotlin <<'KT'
@Preview fun P(); fun work() {
    GlobalScope.launch {}
}
KT
expect "preview: bodiless preview ended by a semicolon" 1 android_global_scope "$main"
fresh; kotlin <<'KT'
@Preview fun interface X {
    fun work() { GlobalScope.launch {} }
}
KT
expect "preview: fun interface is not a preview function" 1 android_global_scope "$main"
fresh; kotlin <<'KT'
@Preview
fun P() = Box(
fun work() {
    GlobalScope.launch {}
}
KT
expect "preview: unclosed bracket in expression body is malformed" 2
fresh; kotlin <<'KT'
@Preview
@Composable
fun P() {
    GlobalScope.launch {}
}
KT
expect "preview: a block body is skipped" 0

for source in 'val a = "open' 'val a = """open' '/* open' 'fun `open() {}'; do
  fresh; printf '%s\n' "$source" >"$app/$main"
  expect "unterminated: $source" 2
  assert_contains "unterminated: names file and line for $source" "$out" "$main:1"
done

# Only the literal "= false" on the allowed path may name the flag (#2428).
# after_false <language> <line>: the line follows a correct setting inside jniLibs.
after_false() {
  if [ "$1" = kotlin ]; then
    inside_jnilibs < <(printf 'useLegacyPackaging = false\n%s\n' "$2")
  else
    fresh
    printf 'android {\n  packagingOptions {\n    jniLibs {\n      useLegacyPackaging = false\n      %s\n    }\n  }\n}\n' "$2" | groovy
  fi
}
for line in 'useLegacyPackaging?.apply { set(true) }' 'useLegacyPackaging!!.apply { set(true) }' \
  'useLegacyPackaging?.let { it.set(true) }' 'useLegacyPackaging.apply({ set(true) })' \
  '`useLegacyPackaging` = true' '`useLegacyPackaging` = false' 'with(useLegacyPackaging) { set(true) }' \
  'useLegacyPackaging.apply { set(true) }' 'useLegacyPackaging { set(true) }' 'useLegacyPackaging.set(true)' \
  'useLegacyPackaging.set(false)' 'useLegacyPackaging |= true' 'useLegacyPackaging(true)' \
  'setUseLegacyPackaging(true)' 'this.useLegacyPackaging = false' 'also { useLegacyPackaging = true }' \
  'also { useLegacyPackaging = false }' 'println(useLegacyPackaging)' 'val a = useLegacyPackaging' \
  'if (useLegacyPackaging == false) { println("off") }' 'val m = useLegacyPackaging.map { it }' \
  'println("${useLegacyPackaging}")' 'javaClass.getMethod("setUseLegacyPackaging")' \
  'val note = "useLegacyPackaging = false"'; do
  after_false kotlin "$line"
  v16 "other mention: $line"
  assert_contains "other mention: reports line 5: $line" "$out" "$bk:5:"
done
for line in 'useLegacyPackaging true' 'useLegacyPackaging false' "delegate.'useLegacyPackaging' = true" \
  'delegate."useLegacyPackaging" = true' "setProperty('useLegacyPackaging', true)" \
  'println useLegacyPackaging' 'with(it) { useLegacyPackaging = true }'; do
  after_false groovy "$line"
  v16 "Groovy other mention: $line" "app/build.gradle"
done
fresh; groovy <<'GROOVY'
android { packagingOptions { jniLibs { useLegacyPackaging false } } }
GROOVY
v16 "Groovy form without = is not the literal setting" "app/build.gradle"
for write in 'afterEvaluate { android.packaging.jniLibs.useLegacyPackaging = true }' \
  'afterEvaluate { android.packaging.jniLibs.useLegacyPackaging = false }' \
  'project.android.packaging.jniLibs.useLegacyPackaging = true' \
  'android.packaging.jniLibs.run { useLegacyPackaging = true }' \
  'android { packaging { dex { useLegacyPackaging = true } } }' \
  'println(android.packaging.jniLibs.useLegacyPackaging)'; do
  fresh; gradle <<KTS
android.packaging.jniLibs.useLegacyPackaging = false
$write
KTS
  v16 "other mention outside the path: $write"
done
fresh; gradle <<'KTS'
android { packaging { jniLibs { useLegacyPackaging=false } } }
// useLegacyPackaging = true
/* outer /* useLegacyPackaging = true */ still a comment: useLegacyPackaging = true */
KTS
expect "16kb: no spaces around =, and mentions in comments, pass" 0

# Gradle files other than build.gradle are checked for mentions, and need no setting.
fresh; printf 'android.packaging.jniLibs.useLegacyPackaging = true\n' >"$app/app/native.gradle"
v16 "override in an applied script" "app/native.gradle"
fresh; printf 'android { packaging { jniLibs { useLegacyPackaging = true } } }\n' >"$app/app/native.gradle.kts"
v16 "override in an applied Kotlin script" "app/native.gradle.kts"
fresh; printf 'rootProject.name = "sample"\n' >"$app/settings.gradle.kts"; printf 'def p = /x/\n' >"$app/app/other.gradle"
expect "16kb: other Gradle files without the flag are not parsed" 0
fresh; printf 'subprojects { afterEvaluate { android.packaging.jniLibs.useLegacyPackaging = true } }\n' >"$app/build.gradle.kts"
v16 "override in a root file that does not configure android" "build.gradle.kts"

# A genuine read is exempted through the baseline, and nothing more slips in under it.
after_false kotlin 'println(useLegacyPackaging)'
v16 "read without a baseline"
reads="$tmp/reads.json"
expect "16kb: read is recorded in a baseline" 0 "" "" --baseline "$reads" --write-baseline
expect "16kb: baselined read passes" 0 "" "" --baseline "$reads"
change "$bk" 's/println(useLegacyPackaging)/println(useLegacyPackaging)\
useLegacyPackaging = true/'
expect "16kb: override beside a baselined read fails" 1 play_16kb_packaging "$bk" --baseline "$reads"
assert_contains "16kb: names the regression" "$out" "play_16kb_packaging actual=2 > baseline=1"
fresh
printf '<resources xmlns:android="http://schemas.android.com/apk/res/android"><string name="app_name">S</string><string name="b" android:translatable="false">B</string></resources>\n' >"$app/$res/values/strings.xml"
printf '<resources><string name="app_name">S</string></resources>\n' >"$app/$ja"
expect "strings: android:translatable=false key only in values" 0

# Unbalanced ( ) [ ] { } is malformed source, never a pass.
unbalanced() {
  fresh; printf '%s\n' "$1" >"$app/$main"
  expect "unbalanced: $1" 2
  assert_contains "unbalanced: names file and line for $1" "$out" "$main:1"
}
for source in 'fun broken() {' 'val a = f(1' 'val a = b[0' '}' 'val a = 1)' 'val a = 1]' \
  'fun a() { f(1] }' 'val a = [1)' 'fun a() { ( }' 'val a = "${ ( }"' 'val a = "${ ] }"'; do
  unbalanced "$source"
done
fresh; printf 'fun a() {\n    b()\n' >"$app/$main"
expect "unbalanced: unclosed brace on a later line" 2
assert_contains "unbalanced: names the line of the opener" "$out" "unclosed '{' at $main:1"
fresh; printf 'fun a() {}\n}\n' >"$app/$main"
expect "unbalanced: extra closer" 2
assert_contains "unbalanced: names the line of the closer" "$out" "unmatched '}' at $main:2"
fresh; kotlin <<'KT'
// } ) ] ( [ {
/* { /* ( */ [ */
val a = "} ) ] ( [ {"
val b = """
} ) ] ( [ {
"""
val c = '{'
val d = ')'
val e = '"'
val f = "\"{"
val g = "\${"
val h = "x ${listOf("}", "(")[0]} y ${ run { "]" } }"
val i = """${"{"} $h ["""
fun `a ( name {`() {}
KT
expect "balanced: brackets in comments, strings and names are ignored" 0
fresh; printf 'fun broken() {\n' >"$app/$main"; printf '{"android_global_scope": 7}\n' >"$tmp/kept.json"; cp "$tmp/kept.json" "$tmp/kept.orig"
expect "unbalanced: --write-baseline exits 2" 2 "" "" --baseline "$tmp/kept.json" --write-baseline
if cmp -s "$tmp/kept.json" "$tmp/kept.orig"; then ok "unbalanced: baseline unchanged"; else bad "unbalanced: baseline changed"; fi

# 11. Every toml block in the standards doc parses
doc="$root/docs/standards/android-ui-standards.md"
if python3 -c 'import tomllib' 2>/dev/null; then
  if python3 - "$doc" <<'PY'
import re, sys, tomllib
blocks = re.findall(r"^```toml\n(.*?)^```", open(sys.argv[1], encoding="utf-8").read(), re.S | re.M)
for block in blocks:
    tomllib.loads(block)
sys.exit(0 if blocks else "no toml block found")
PY
  then ok "docs: toml blocks parse"; else bad "docs: toml blocks do not parse"; fi
else
  echo "skip docs toml check (this Python has no tomllib)"
fi

# 12. Opt-in android_form_error_without_focus
fe="$tmp/form-error"
mkdir -p "$fe/ui"
fe_cfg="$tmp/form-error.json"
printf '{"opt_in_rules": ["android_form_error_without_focus"]}\n' >"$fe_cfg"
cat >"$fe/ui/SignUpScreen.kt" <<'EOF'
@Composable
fun SignUpScreen(errorMessage: String?) {
    OutlinedTextField(value = "", onValueChange = {})
    if (errorMessage != null) {
        AlertDialog(
            onDismissRequest = {},
            confirmButton = {},
            text = { Text(errorMessage) },
        )
    }
}
EOF
out=$(bash "$checker" --root "$fe" --config "$fe_cfg" 2>&1); rc=$?
assert_eq "form error: alert without FocusRequester fails" "$rc" 1
assert_contains "form error: rule named at dialog line" "$out" "ui/SignUpScreen.kt:5: [android_form_error_without_focus]"

out=$(bash "$checker" --root "$fe" 2>&1); rc=$?
assert_eq "form error: rule is off without opt_in_rules" "$rc" 0

bl="$tmp/form-error-baseline.json"
bash "$checker" --root "$fe" --config "$fe_cfg" --baseline "$bl" --write-baseline >/dev/null 2>&1
out=$(bash "$checker" --root "$fe" --config "$fe_cfg" --baseline "$bl" 2>&1); rc=$?
assert_eq "form error: baselined screen passes" "$rc" 0
cp "$fe/ui/SignUpScreen.kt" "$fe/ui/LoginScreen.kt"
out=$(bash "$checker" --root "$fe" --config "$fe_cfg" --baseline "$bl" 2>&1); rc=$?
assert_eq "form error: new unbaselined screen fails" "$rc" 1
assert_contains "form error: regression reported" "$out" "FAIL regression: android_form_error_without_focus actual=2 > baseline=1"
rm "$fe/ui/LoginScreen.kt"

cat >"$fe/ui/SignUpScreen.kt" <<'EOF'
@Composable
fun SignUpScreen(errorMessage: String?) {
    val first = remember { FocusRequester() }
    OutlinedTextField(value = "", onValueChange = {}, modifier = Modifier.focusRequester(first))
    if (errorMessage != null) {
        AlertDialog(onDismissRequest = {}, confirmButton = {}, text = { Text(errorMessage) })
    }
}
EOF
out=$(bash "$checker" --root "$fe" --config "$fe_cfg" 2>&1); rc=$?
assert_eq "form error: FocusRequester passes" "$rc" 0

cat >"$fe/ui/SignUpScreen.kt" <<'EOF'
@Composable
fun Notice(errorMessage: String) {
    AlertDialog(onDismissRequest = {}, confirmButton = {}, text = { Text(errorMessage) })
}
EOF
out=$(bash "$checker" --root "$fe" --config "$fe_cfg" 2>&1); rc=$?
assert_eq "form error: no text input passes" "$rc" 0

cat >"$fe/ui/SignUpScreen.kt" <<'EOF'
@Composable
fun Confirm() {
    TextField(value = "", onValueChange = {})
    AlertDialog(
        onDismissRequest = {},
        text = { Text(stringResource(R.string.discard)) },
        confirmButton = { TextButton(onClick = {}) { Text(stringResource(R.string.ok), color = MaterialTheme.colorScheme.error) } },
    )
}
EOF
out=$(bash "$checker" --root "$fe" --config "$fe_cfg" 2>&1); rc=$?
assert_eq "form error: non-error dialog passes" "$rc" 0

printf '{"opt_in_rules": ["android_bogus"]}\n' >"$fe_cfg"
out=$(bash "$checker" --root "$fe" --config "$fe_cfg" 2>&1); rc=$?
assert_eq "form error: unknown opt-in rule exits 2" "$rc" 2

echo "check-android-ui-standards.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
