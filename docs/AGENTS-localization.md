# Localization — how critical rule 11 works

Root rules live in [`../AGENTS.md`](../AGENTS.md). The rule: **all user-visible text lives in `Sources/MacMuster/Resources/Localizable.xcstrings`.** The source language is English, and the catalog has no translations yet.

- **Call sites.** Anything shown to the user goes through `String(localized:)` or a SwiftUI `LocalizedStringKey` initializer: `Text("…")`, `Button("…")`, `Toggle("…")`, `Label("…")`, `.help`, `.accessibilityLabel`, `NSAlert` title/message/buttons, menu item and window titles.
- **Never pass a `String` variable to `Text`.** That skips localization. Use `Text(verbatim:)` only for non-prose data such as paths and version numbers.
- **Add the catalog key in the same change**, with `"extractionState" : "manual"`. Format-string keys use `%@` / `%lld` placeholders.
- **What the test catches.** `LocalizationTests.testUserVisibleLiteralsAreInCatalog` fails when a plain literal at those call sites is missing from the catalog. It cannot see interpolated or variable strings, so check those by hand. If you introduce a new UI string API, extend its call-site pattern. Use its `notUserVisible` set only for strings that must not be localized.
- **Exceptions:** identifiers, and strings code matches on exactly. Example: the stray Settings-window title `"<process name> Settings"` in `AppDelegate` (see [platform hack 1](AGENTS-platform-hacks.md)).
