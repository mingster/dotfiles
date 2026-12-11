# iOS and iPadOS UI Standards

Shared platform baseline for SwiftUI, iOS, and iPadOS apps. This document lives in `mingster/dotfiles` and defines universal platform rules, static lint checks, and the visual review gate. Each product repository keeps only its thin brand token palette, screen inventory, and ratcheting baseline file.

## Primary Baselines

Follow Apple Human Interface Guidelines (HIG) as the primary reference:

* [Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/)
* [Layout and Safe Areas](https://developer.apple.com/design/human-interface-guidelines/layout)
* [Navigation and Tab Bars](https://developer.apple.com/design/human-interface-guidelines/tab-bars)
* [Modality (Sheets and Popovers)](https://developer.apple.com/design/human-interface-guidelines/modality)
* [Typography and Dynamic Type](https://developer.apple.com/design/human-interface-guidelines/typography)
* [Color and Dark Mode](https://developer.apple.com/design/human-interface-guidelines/color)
* [Accessibility](https://developer.apple.com/design/human-interface-guidelines/accessibility)

## Universal Fail Criteria (iOS and iPadOS)

Any pull request or QA run fails if it violates these criteria:

1. **No redundant `.large` titles on root tabs.** Top-level tab views must use `.navigationBarTitleDisplayMode(.inline)` (or a custom compact header) instead of `.navigationBarTitleDisplayMode(.large)` to avoid wasted vertical space and jarring scroll jumps on root tabs.
2. **No forms or editors inside `.popover(`. ** Detail, edit, and form screens must present in `.sheet` or `.fullScreenCover` with explicit cancel and save actions. Reserve `.popover` for lightweight, non-form contextual pickers on iPadOS.
3. **Crisp modal header actions (`>= 44 pt`).** Every interactive modal header control (close, cancel, save, back) must provide at least a `44 pt x 44 pt` hit target, clear primary or destructive styling, and zero text truncation.
4. **Immediate local state refresh.** After any user mutation (create, edit, delete, toggle), update local view state immediately (optimistically or from the mutation response). Lists, badges, and detail views must never stay stale until a manual pull to refresh.
5. **Dynamic Type and font scaling.** Use semantic text styles (`.body`, `.headline`, `.subheadline`, `.callout`, `.caption`) or `@ScaledMetric` / `relativeTo:` scaling. Avoid fixed `.font(.system(size: ...))` on body copy. Every screen must remain readable without overlap or clipped controls at `1.3x` and `2.0x` (Accessibility) text sizes.
6. **Safe areas and adaptive layouts.** Respect safe area insets (notch, Dynamic Island, home indicator, iPad split view, and Stage Manager). Never clip primary actions behind system chrome or keyboard overlays.
7. **Design tokens and Light/Dark parity.** Never hardcode hex colors (`Color(hex: ...)`, `UIColor(hex: ...)`, or raw `#RRGGBB` color literals) outside dedicated theme or token files. Every surface, border, and foreground must adapt cleanly in both Light Mode and Dark Mode.
8. **Copy parity and localization.** Keep all user-visible copy in localization catalogs (`Localizable.xcstrings` or `*.lproj/Localizable.strings`). Every supported locale must stay in key parity with the base locale.

## Static Linter (`script/check-ios-ui-standards.sh`)

Run the standalone linter against any SwiftUI repository:

```bash
bash ~/dotfiles/script/check-ios-ui-standards.sh \
  --root /path/to/ios-app \
  --profile mobile \
  --config /path/to/ios-app/ios-ui-standards.json \
  --baseline /path/to/ios-app/ios-ui-baseline.json
```

### Supported Flags

* `--root <dir>`: repository or source directory to scan (defaults to `.`).
* `--profile <mobile|tv|both>`: target profile (`mobile` for iOS/iPadOS, `tv` for tvOS touch-only gesture checks, `both` for all). Defaults to `mobile`.
* `--config <json>`: optional JSON config overriding `theme_file_patterns`, `root_tab_files`, `sheet_file_patterns`, `ignore_paths`, and `banned_url_patterns`.
* `--baseline <json>`: ratcheting baseline file mapping rule IDs to allowed violation counts.
* `--write-baseline`: writes current violation counts to the `--baseline` path and exits `0`.
* `--play-compliance`: runs store policy checks (configurable `banned_url_patterns` and `*.lproj/Localizable.strings` key parity).

### Ratcheting Baseline Semantics

The linter enforces strict ratcheting when `--baseline` is provided:

* **Regression (`actual > baseline`):** exits `1` and reports the new violations.
* **Stale-high baseline (`actual < baseline`):** exits `1` and instructs the author to rerun with `--write-baseline` so fixed debt can never regress silently.
* **Exact match (`actual == baseline`):** exits `0`.

### Exit Codes

| Exit | Meaning |
| --- | --- |
| `0` | Every check read its subject and the subject complies (or matches the baseline) |
| `1` | A rule is broken |
| `2` | Cannot verify: bad arguments, config or baseline, an unreadable file or folder, undecodable text, or unbalanced source. The baseline file is left untouched |

An unknown config key, a value that is not a list of strings and a bad regex all exit `2`. Baseline values are whole numbers, 0 or more. A folder matched by `ignore_paths` is never opened. A symlinked folder is not followed and prints a `note:` line. The code shared with the Android checker is in `script/lib/ui_standards.py` (standard library, Python 3.9 or newer).

## Limits

The checker is a quick check, not a Swift parser. It removes comments and string contents first, so a rule never passes because the right words sit in a comment or a string. Its rules are line based heuristics and can miss cases or report too much. It does not run Xcode. For Android, the type aware check is Layer B (Gradle lint) in the Android standards.

* An unterminated comment or string exits `2`.
* A `(`, `[` or `{` that is never closed, an extra closer or a mismatched pair in a `.swift` file exits `2`. Brackets in comments and strings do not count. Brackets inside string interpolation do.
* Swift regex literals are not recognised, so a regex literal that holds a quote, `/*` or a lone bracket can exit `2`. List such a file in `ignore_paths`.
* Locale parity (`--play-compliance`) reads only `*.lproj/Localizable.strings`, as comments plus `"key" = "value";` statements (UTF-8, or UTF-16 with a byte order mark). Anything else in the file exits `2`.
* `.xcstrings` files and strings tables with other names are not read.
* A project with no `Localizable.strings` passes the parity check.
* In the Android checker, a `/` in a Groovy build file whose predecessor is not a number, `)`, `]` or a name that is not a keyword exits `2`.
* Banned patterns search the raw text of `.swift`, `.strings` and `.plist` files, comments included. A binary plist cannot be decoded and exits `2`.

### Project Config Example

```json
{
  "theme_file_patterns": ["Theme", "Color", "Palette", "Token", "DesignSystem"],
  "root_tab_files": ["HomeTabView.swift", "ProfileTabView.swift"],
  "sheet_file_patterns": ["Detail", "Edit", "Sheet", "Form", "Modal"],
  "ignore_paths": ["Generated/", "Previews/"],
  "banned_url_patterns": ["example-external-checkout\\.invalid"]
}
```

## Visual Review Gate Template

Every UI pull request and pre-release QA pass must verify touched screens across the matrix below and record a single mandatory verdict line in the PR or QA comment.

### Verification Matrix

| Dimension | Required Coverage |
| --- | --- |
| Device & orientation | iPhone portrait (and landscape if supported), iPad portrait and landscape |
| Appearance | Light Mode and Dark Mode |
| Dynamic Type | `1.0x` (Default), `1.3x` (Large), and `2.0x` (Accessibility) |
| Safe areas | Notch / Dynamic Island, home indicator, keyboard open state |
| Design baseline | Every touched screen checked against the project design baseline or HIG reference |

### Verdict Format

Include one of the following exact lines in the review or QA report:

```text
Design Parity: PASS
```

```text
Design Parity: FAIL
```

When reporting `Design Parity: FAIL`, list each failing screen, the violated criterion, and an attached screenshot link.
