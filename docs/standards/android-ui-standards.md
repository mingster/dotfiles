# Android UI Standards (Jetpack Compose Mobile and Android TV)

Shared platform baseline for Android applications built with Jetpack Compose (Material Design 3 for phones and tablets, plus Android TV / Google TV). This document lives in `mingster/dotfiles` and defines universal platform rules, the dual-layer lint setup, Play Store compliance checks, and the visual review gate. Each product repository keeps only its thin brand tokens, screen inventory, and ratcheting baseline file.

## Primary Baselines

* [Material Design 3](https://m3.material.io/)
* [Jetpack Compose Guidelines](https://developer.android.com/develop/ui/compose)
* [Android TV Design Guidelines](https://developer.android.com/design/ui/tv)
* [Google Play Developer Policy Center](https://play.google.com/about/developer-content-policy/)

## Core Jetpack Compose Rules

These rules apply to every Android target (`mobile`, `tv`, and `both`):

1. **No hardcoded `Color(0x...)` outside Theme files.** Always resolve colors through `MaterialTheme.colorScheme` or dedicated theme/token files (`*Theme*.kt`, `*Color*.kt`, `*Palette*.kt`, `*Token*.kt`). Support both Light and Dark themes.
2. **No hardcoded user-visible strings in `Text("...")`.** Load all user-facing copy through `stringResource(R.string.*)` or `pluralStringResource(...)` so every locale stays in sync.
3. **Mandatory `contentDescription` on icon actions.** Every `IconButton` and interactive `Icon` must supply a meaningful localized `contentDescription`. Reserve `contentDescription = null` strictly for purely decorative icons paired with visible text.
4. **Minimum touch target size (`>= 48.dp`).** Interactive controls (`Button`, `IconButton`, `clickable`, `toggleable`, `selectable`, `Checkbox`, `Switch`, `RadioButton`) must maintain at least a `48.dp x 48.dp` touch target.
5. **Typography scaling (`>= 11.sp`, never `.dp`).** Never specify font sizes in `.dp`. Keep readable text at `11.sp` or larger, and verify layouts at `1.3x` and `2.0x` system font scales without overlap or clipped actions.
6. **No nested modals.** Never present an `AlertDialog` or `ModalBottomSheet` nested inside another `AlertDialog` or `ModalBottomSheet`. Flatten multi-step flows or use in-sheet navigation.
7. **Coroutine and state safety.**
   * Never swallow `CancellationException` inside `runCatching`. Always rethrow `CancellationException` (for example, `onFailure { if (it is CancellationException) throw it }`) or use a structured helper.
   * Never use `GlobalScope.launch` or `GlobalScope.async`. Use `viewModelScope`, `lifecycleScope`, or `rememberCoroutineScope()`.
   * Never launch coroutines directly in the composition body. Trigger side effects through `LaunchedEffect`, `DisposableEffect`, or user event callbacks with `rememberCoroutineScope()`.

## `mobile` Profile (Phone and Tablet)

* **Adaptive layouts:** support Compact, Medium, and Expanded `WindowSizeClass` widths (phone portrait/landscape and tablet portrait/landscape).
* **Edge-to-Edge `WindowInsets`:** call `enableEdgeToEdge()` and apply `safeDrawingPadding()`, `statusBarsPadding()`, `navigationBarsPadding()`, or `imePadding()` so system bars and soft keyboards never obscure content.
* **Touch targets and typography:** enforce the `48.dp` touch target floor and `11.sp` font floor across all screen sizes.

## `tv` Profile (Android TV and Google TV)

* **TV components:** prefer `androidx.tv.material3` (or Leanback for legacy screens) over mobile-only touch components.
* **D-pad focus navigation:** every interactive element must be reachable via D-pad directional keys with an unmistakable focus indicator (scale, border, or glow) and zero focus traps.
* **5% overscan safe area:** keep all text, controls, and focal content inside the 5% overscan margin (at least `27.dp` top/bottom and `48.dp` left/right at 1080p).
* **Landscape-only:** design strictly for 16:9 landscape viewports; do not assume portrait orientation.
* **No touch-only gestures:** avoid `SwipeToDismissBox`, `detectHorizontalDragGestures`, `.draggable(`, or `.swipeable(` without an equivalent D-pad `onKeyEvent` / `onPreviewKeyEvent` fallback.

## Play Store Compliance Checklist (`--play-compliance`)

Enable `--play-compliance` on release branches and pre-submission checks:

1. **16 KB ELF page size alignment:** configure `packaging { jniLibs { useLegacyPackaging = false } }` inside `android { }` in every module's `build.gradle.kts` (or `build.gradle`) so native libraries align for 16 KB page-size Android devices.
2. **Adaptive monochrome icon:** include a `<monochrome android:drawable="..." />` layer inside the `<adaptive-icon>` XML so themed icons render cleanly on Android 13+.
3. **`strings.xml` locale parity:** every locale's `strings.xml` must have the same translatable keys as `values/strings.xml` in the same `res` folder, with zero missing or orphaned keys.
4. **Configurable banned external-payment URL and keyword patterns:** configure `banned_url_patterns` in `--config` JSON to catch disallowed external checkout URLs or policy-violating billing text before Play review.

The exact contract of each check is under [Limits](#limits).

## Dual-Layer Lint Strategy

### Layer A: Fast Static Linter (`script/check-android-ui-standards.sh`)

Runs repo-wide in under 2 seconds with zero Gradle overhead and enforces a ratcheting baseline:

```bash
bash ~/dotfiles/script/check-android-ui-standards.sh \
  --root /path/to/android-app \
  --profile mobile \
  --config /path/to/android-app/android-ui-standards.json \
  --baseline /path/to/android-app/android-ui-baseline.json \
  --play-compliance
```

Supported flags:

* `--root <dir>`: directory to scan (defaults to `.`).
* `--profile <mobile|tv|both>`: selects Core + mobile, Core + TV, or all rules (defaults to `mobile`).
* `--config <json>`: optional JSON config (`theme_file_patterns`, `ignore_paths`, `banned_url_patterns`).
* `--baseline <json>`: ratcheting baseline file. Fails on regressions (`actual > baseline`) and stale-high baselines (`actual < baseline`).
* `--write-baseline`: writes current counts to `--baseline` and exits `0`.
* `--play-compliance`: enables the four Play Store compliance checks above and prints how many build files, adaptive icons and strings files were read.

Exit codes:

| Exit | Meaning |
| --- | --- |
| `0` | Every check read its subject and the subject complies (or matches the baseline) |
| `1` | A rule is broken, or a required subject is missing |
| `2` | Cannot verify: bad arguments, config or baseline, an unreadable file or folder, undecodable text, malformed XML, or unbalanced source. The baseline file is left untouched |

An unknown config key, a value that is not a list of strings and a bad regex all exit `2`. Baseline values are whole numbers, 0 or more. A folder matched by `ignore_paths` (for example `"Generated/"`) is never opened. A symlinked folder is not followed and prints a `note:` line. The code shared with the iOS checker is in `script/lib/ui_standards.py` (standard library, Python 3.9 or newer).

## Limits

Layer A is a quick check, not a Kotlin or Groovy parser. It removes comments and string contents first, so a rule never passes because the right words sit in a comment or a string. Apart from the Play checks below, its rules are line based heuristics and can miss cases or report too much. Layer B (Gradle lint) is the type aware check.

An unterminated comment or string exits `2`. So does a `(`, `[` or `{` that is never closed, an extra closer or a mismatched pair in a `.kt` file (and, with `--play-compliance`, in a `build.gradle.kts` file). Brackets in comments, strings, character literals and backtick names do not count. Brackets inside string interpolation do. Groovy `.gradle` files are not checked for `()` and `[]`.

What the Play checks accept:

* **16 KB packaging.** Each `build.gradle.kts` or `build.gradle` that configures `android` must contain `useLegacyPackaging = false` on the path `android` > `packaging` (or `packagingOptions`) > `jniLibs`, written as nested blocks, a dotted name, or a mix of both (libraries too, which a team can record in the baseline). At least one such file must exist. That literal is the only allowed mention of `useLegacyPackaging` in any `*.gradle` or `*.gradle.kts` file. Every other mention outside a comment is a finding, including reads, strings, backtick names, `setUseLegacyPackaging`, `.set(false)`, the Groovy form without `=`, and the same literal inside any other block.
* **Exempting a read.** A genuine read of the value is recorded in the baseline. The baseline holds a count per rule, so it cannot tell when one finding is swapped for another. Review any change to a line that is recorded there.
* **What the 16 KB check cannot see.** A change that never spells the name (a variable that holds `jniLibs`, a name built from parts), or one made by a plugin or a script outside `*.gradle` and `*.gradle.kts`.
* **Convention plugins.** Settings made in convention plugins or `configure<...> { }` count as missing. Set them in the module or record them in the baseline.
* **Groovy slashy strings** (`/.../` and `$/.../$`) are not supported. A `/` whose predecessor is not a number, `)`, `]` or a name that is not a keyword is read as a Groovy slashy string and exits `2`.
* **Monochrome icon.** Every XML file in a `mipmap*` or `drawable*` folder whose root is `<adaptive-icon>` needs a direct `<monochrome>` child with an `android:drawable` attribute or an inline child element. With `--profile mobile` or `both`, at least one adaptive icon must exist. TV apps use a banner, so `tv` does not require one.
* **Locale parity.** `string`, `plurals` and `string-array` names are compared, without `translatable="false"` (or `android:translatable="false"`) entries. A folder is a locale when its first qualifier after `mcc` and `mnc` is a language (`values-ja`, `values-zh-rTW`, `values-b+sr+Latn`). Folders such as `values-night`, `values-v31` or `values-car` are skipped. String resources in any other file than `strings.xml` are not read.
* **Banned patterns** search the raw text of `.kt`, `.xml`, `.gradle` and `.gradle.kts` files, comments included.

### Layer B: Gradle Android Lint, Compose Lint Checks, and ktlint Recipe

Adopt Layer B in each Android repository's Gradle build for compiler-backed AST and type-aware checks:

```toml
# gradle/libs.versions.toml
[versions]
composeLintChecks = "1.4.2"
ktlintPlugin = "12.1.2"

[libraries]
slack-compose-lint-checks = { module = "com.slack.lint.compose:compose-lint-checks", version.ref = "composeLintChecks" }

[plugins]
ktlint = { id = "org.jlleitschuh.gradle.ktlint", version.ref = "ktlintPlugin" }
```

```kotlin
// app/build.gradle.kts
plugins {
    alias(libs.plugins.ktlint)
}

android {
    lint {
        abortOnError = true
        warningsAsErrors = false
        checkDependencies = true
        baseline = file("lint-baseline.xml")
    }
    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}

dependencies {
    lintChecks(libs.slack.compose.lint.checks)
}
```

Run Layer B in CI alongside Layer A:

```bash
./gradlew lintDebug ktlintCheck
```

## Visual Review Gate Template

Every UI pull request and pre-release QA pass must verify touched screens across the matrix below and post the mandatory verdict line.

### Verification Matrix

| Dimension | `mobile` Profile | `tv` Profile |
| --- | --- | --- |
| Viewport & orientation | Phone portrait and landscape, Tablet portrait and landscape | 1080p and 4K 16:9 landscape with 5% overscan safe area guides |
| Appearance | Light Mode and Dark Mode | Dark TV theme (and Light if supported) |
| Font scale | `1.0x`, `1.3x`, and `2.0x` | `1.0x`, `1.3x`, and `2.0x` |
| Input & insets | Edge-to-Edge `WindowInsets`, IME keyboard open | Full D-pad navigation, visible focus ring, zero focus traps |
| Design baseline | Every touched screen checked against the project design baseline or M3 reference | Every touched screen checked against the project design baseline or TV reference |

### Verdict Format

Include one of the following exact lines in the review or QA report:

```text
Design Parity: PASS
```

```text
Design Parity: FAIL
```

When reporting `Design Parity: FAIL`, list each failing screen, the violated criterion, and an attached screenshot link.
