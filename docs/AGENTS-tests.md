# Tests — contributor guide

Root rules live in [`../AGENTS.md`](../AGENTS.md); this file is the test-specific detail.

- **XCTest only.** Each file: `import XCTest` + `@testable import MacMuster`; `@MainActor final class XxxTests: XCTestCase`. Naming `test<Behavior><Condition>`; group with `// MARK: -`.
- **No mocks or protocols.** Extract pure units (`nonisolated static` helpers, `internal` members) and test those.
- **Shared global state — know the side effects:**
  - Tests use `UserDefaults.standard` and reset keys with `clearAllUserDefaultsState()`, which clears the single list in `Tests/TestDefaults.swift`. Add a key there when `PreferencesStore` gains one.
  - Tests use the **real** `~/Library/Caches/MacMuster/icons-v4` and call `IconCacheManager.shared.clearAll()`, so a test run wipes the installed app's icon cache (it rebuilds on next launch).
  - Singletons are shared, so suites are not parallel-safe: never run `swift test --parallel`.
- **Environment-dependent tests** use `/System/Applications/Calculator.app` and `XCTSkip` when it is absent — a skip is not a pass; report it. Stock apps live under `/System/Applications` (e.g. `Utilities/Terminal.app`), not `/Applications`; a guard on a path that no longer exists silently turns a test into a permanent skip, so check skips against the real filesystem.
- **No system UI from tests**: a test must not trigger a real alert, panel, or app launch the user can see. `ApplicationService.launchApplication` is safe with nonexistent paths (fails fast); launching real apps is limited to Finder, which is always running.
- **Localization coverage**: `LocalizationTests.testUserVisibleLiteralsAreInCatalog` reads `Sources/` and the catalog directly. Extend its call-site pattern if you introduce a new UI string API; use its `notUserVisible` set only for strings that must not be localized.
- **Opt-in**: `ReadmeImageGen` renders screenshots (`GEN_README_IMAGES=1 swift test --filter ReadmeImageGen`); never run it in normal passes.
- Suites worth copying: `ScannerHardeningTests`, `BackupIntegrityTests`, `OrderingStabilityTests`, `RefreshReasonTests`, `LocalizationTests`.
