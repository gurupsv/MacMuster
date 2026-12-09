# Tests — contributor guide

Root rules live in [`../AGENTS.md`](../AGENTS.md); this file is the test-specific detail.

- **XCTest only.** Each file: `import XCTest` + `@testable import MacMuster`; `@MainActor final class XxxTests: XCTestCase`. Naming `test<Behavior><Condition>`; group with `// MARK: -`.
- **No mocks or protocols.** Extract pure units (`nonisolated static` helpers, `internal` members) and test those.
- **Shared global state — know the side effects:**
  - Tests use `UserDefaults.standard` and reset keys with `clearAllUserDefaultsState()`, which clears the single list in `Tests/TestDefaults.swift`. Add a key there when `PreferencesStore` gains one.
  - Tests use the **real** `~/Library/Caches/MacMuster/icons-v4` and call `IconCacheManager.shared.clearAll()`, so a test run wipes the installed app's icon cache (it rebuilds on next launch).
  - Singletons are shared, so suites are not parallel-safe: never run `swift test --parallel`.
- **Environment-dependent tests** use `/System/Applications/Calculator.app` and `XCTSkip` when it is absent — a skip is not a pass; report it. Stock apps live under `/System/Applications` (e.g. `Utilities/Terminal.app`), not `/Applications`; a guard on a path that no longer exists silently turns a test into a permanent skip, so check skips against the real filesystem.
- **No system UI from tests**: a test must never raise anything a human has to click: an `NSAlert`, an open/save panel, or a LaunchServices system alert ("File Not Found", "can't be opened"). One stuck modal hangs `swift test` forever.
  - Alerts go through `AlertPresenter.handler` (`AlertHelper.swift`). Any test whose code path can reach `NSAlert.showError/showInfo` must replace the handler with a recorder, assert on the `Request`, and restore `AlertPresenter.modalHandler` in `defer`/`tearDown`. Never call `NSAlert.runModal()` directly in `Sources/`.
  - App launches go through `ApplicationService.shared.opener`. A path that merely *exists* (an empty `Foo.app` directory) still reaches LaunchServices and pops "File Not Found". A test that needs the launch branch past the `fileExists` guard must stub `opener` and restore it in `defer`. Real launches are limited to Finder (always running); nonexistent paths fail fast and are safe.
  - If you add a new modal/panel/system-UI call site, give it the same injectable seam in the same change.
- **Anti-pattern — a fake bundle that exists on disk, then a real launch.** Seen in `IconRefreshSchedulingTests.testKeyboardLaunchRequestsAnIconRefresh`: the test made an empty `Foo.app` directory (so the catalog and icon code had something to stat) and then called `NavigationSelection.launchSelectedApp()`. The path passed `ApplicationService`'s `fileExists` guard, so `NSWorkspace.openApplication` ran on a bogus bundle and macOS raised a "File Not Found" alert that needed a human click. The run still reported green, so the failure was only visible to whoever was watching the screen.
  - **Why it is easy to miss:** the fixture is correct for the unit under test; only the launch call turns it into a system-UI trigger, and a passing assertion does not prove nothing popped up.
  - **Do instead:** register the app in the catalog, then `removeItem` the bundle *before* any launch call, so `launchApplication` fails fast with no system UI. If the test needs the launch to get past the `fileExists` guard, it needs an injectable launch seam (see the `opener` bullet above) rather than a real or fake bundle.
  - **Rule of thumb:** before adding a test, trace every call it makes to `ApplicationService.launchApplication`, `NSWorkspace`, `NSAlert`, `NSOpenPanel`/`NSSavePanel` and `showError`/`showInfo`. If any is reachable with the fixture you built, the test depends on human input — redesign it.
- **Localization coverage**: `LocalizationTests.testUserVisibleLiteralsAreInCatalog` reads `Sources/` and the catalog directly. Extend its call-site pattern if you introduce a new UI string API; use its `notUserVisible` set only for strings that must not be localized.
- **Opt-in**: `ReadmeImageGen` renders screenshots (`GEN_README_IMAGES=1 swift test --filter ReadmeImageGen`); never run it in normal passes.
- Suites worth copying: `ScannerHardeningTests`, `BackupIntegrityTests`, `OrderingStabilityTests`, `RefreshReasonTests`, `LocalizationTests`.
