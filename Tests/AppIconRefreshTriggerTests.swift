import XCTest
@testable import MacMuster

/// Tests for the event-driven icon refresh paths added with the app-update fix:
/// - `IconCacheManager.cachedIconIsStale(for:)` — the staleness decision both triggers share.
/// - `LibraryScanState.refreshUpdatedAppIcons(_:)` — scan-time refresh of newly-flagged apps.
/// - `LibraryScanState.recordAppLaunch(at:)` / `refreshIconIfBundleChanged(onClickPath:)` —
///   on-click refresh.
@MainActor
final class AppIconRefreshTriggerTests: XCTestCase {

    private var library: LibraryScanState!
    /// Fake "bundle" directories for the pure staleness tests — `currentBundleModificationTime`
    /// only stats the path, so any directory stands in and we control its mtime exactly.
    private var fakeBundles: [String] = []

    override func setUp() async throws {
        clearAllUserDefaultsState()
        // The badge tracker is a singleton whose baseline decides what counts as "newly updated";
        // reset it like `RecentlyUpdatedTrackerTests` does so the wiring test below starts clean.
        RecentlyUpdatedTracker.shared.clearAll()
        library = LibraryScanState()
        IconCacheManager.shared.clearAll()
    }

    override func tearDown() async throws {
        clearAllUserDefaultsState()
        RecentlyUpdatedTracker.shared.clearAll()
        RecentlyUpdatedTracker.shared.persist()
        IconCacheManager.shared.clearAll()
        for path in fakeBundles { try? FileManager.default.removeItem(atPath: path) }
        fakeBundles = []
        library.cleanupTimerAndObservers()
        library = nil
    }

    /// Polls instead of sleeping a fixed interval (same pattern as `ApplicationServiceTests`):
    /// the refresh paths schedule async Tasks whose completion latency varies.
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000) // 20 ms
        }
    }

    private func makeFakeBundle(name: String = "Fake.app") throws -> (path: String, mtime: Date) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MacMusterIconRefreshTests-\(UUID().uuidString)")
            .appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        fakeBundles.append(url.path)
        let mtime = Date()
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        return (url.path, mtime)
    }

    private func solidIcon(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    // MARK: - cachedIconIsStale

    func testCachedIconIsStaleFalseWhenNoCacheEntryExists() throws {
        let (path, _) = try makeFakeBundle()
        XCTAssertNil(IconCacheManager.shared.cachedBundleMtime(for: path), "Precondition: no cache entry")
        // Contract: no entry means "nothing to refresh" — pruning and the normal load paths
        // handle that case; the trigger must not treat a cold cache as stale.
        XCTAssertFalse(IconCacheManager.shared.cachedIconIsStale(for: path))
    }

    func testCachedIconIsStaleFalseWhenCachedMtimeMatchesBundle() throws {
        let (path, mtime) = try makeFakeBundle()
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: mtime)
        XCTAssertNotNil(IconCacheManager.shared.cachedBundleMtime(for: path), "Precondition: entry cached")
        XCTAssertFalse(IconCacheManager.shared.cachedIconIsStale(for: path))
    }

    func testCachedIconIsStaleIgnoresSubsecondMtimeJitter() throws {
        let (path, _) = try makeFakeBundle()
        // Deterministic base whose fractional part is small: the comparison truncates to the whole
        // second, so a jitter of +0.4 s then stays inside the same truncated second regardless of
        // when the test runs — using `Date()`'s random fraction would straddle a second boundary
        // ~40% of the time and make this test flaky.
        let base = Date(timeIntervalSince1970: 1_609_459_200.1) // 2021-01-01 00:00:00.1 UTC
        try FileManager.default.setAttributes([.modificationDate: base], ofItemAtPath: path)
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: base)
        // A sub-second bump inside the same whole second must not read as an update — the check
        // uses `datesEqualIgnoringSubsecond`, the cache's own tolerance.
        try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(0.4)], ofItemAtPath: path)
        XCTAssertFalse(IconCacheManager.shared.cachedIconIsStale(for: path))
    }

    func testCachedIconIsStaleTrueWhenBundleMtimeMovedBeyondOneSecond() throws {
        let (path, mtime) = try makeFakeBundle()
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: mtime)
        // The app-update case: the bundle's mtime moved by whole seconds since the icon was
        // rendered, so the cached artwork is for an older version.
        let updated = mtime.addingTimeInterval(5)
        try FileManager.default.setAttributes([.modificationDate: updated], ofItemAtPath: path)
        XCTAssertTrue(IconCacheManager.shared.cachedIconIsStale(for: path))
    }

    func testCachedIconIsStaleFalseWhenBundleVanished() throws {
        let (path, mtime) = try makeFakeBundle()
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: mtime)
        try FileManager.default.removeItem(atPath: path)
        fakeBundles.removeAll { $0 == path }
        // Nil current mtime (bundle gone) means "nothing to refresh" here; deletion is handled
        // by pruning, not by this check.
        XCTAssertFalse(IconCacheManager.shared.cachedIconIsStale(for: path))
    }

    func testCachedBundleMtimeReturnsNewestAcrossAppearances() throws {
        let (path, older) = try makeFakeBundle()
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: older)
        let newer = older.addingTimeInterval(60)
        IconCacheManager.shared.cacheIcon(solidIcon(.blue), for: path, appearance: .dark, bundleMtime: newer)
        // One lagging duplicate must not keep an app "stale" forever.
        XCTAssertEqual(IconCacheManager.shared.cachedBundleMtime(for: path), newer)
    }

    func testNewestCachedBundleMtimesByAppPathReturnsNewestPerPath() throws {
        let (pathA, older) = try makeFakeBundle(name: "A.app")
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: pathA, appearance: .light, bundleMtime: older)
        // Two variants of one app with different mtimes — the newest must win, matching
        // `cachedBundleMtime`'s per-path rule.
        let newer = older.addingTimeInterval(60)
        IconCacheManager.shared.cacheIcon(solidIcon(.blue), for: pathA, appearance: .dark, bundleMtime: newer)

        let (pathB, mtimeB) = try makeFakeBundle(name: "B.app")
        IconCacheManager.shared.cacheIcon(solidIcon(.green), for: pathB, appearance: .light, bundleMtime: mtimeB)

        // The batch form the scan-time refresh wave uses instead of one per-path lookup.
        let map = IconCacheManager.shared.newestCachedBundleMtimesByAppPath()
        XCTAssertEqual(map[pathA], newer, "Newest entry wins per app path")
        XCTAssertEqual(map[pathB], mtimeB)

        // Contract: the batch result must agree with the single-path rule for every cached path.
        XCTAssertEqual(IconCacheManager.shared.cachedBundleMtime(for: pathA), map[pathA])
        XCTAssertEqual(IconCacheManager.shared.cachedBundleMtime(for: pathB), map[pathB])
    }

    func testNewestCachedBundleMtimesByAppPathOmitsUncachedPath() throws {
        let (path, mtime) = try makeFakeBundle()
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: mtime)

        // The refresh wave treats a missing entry as "nothing to refresh" (the normal load paths
        // own uncached apps), so the batch map must not invent an entry for them.
        let map = IconCacheManager.shared.newestCachedBundleMtimesByAppPath()
        XCTAssertNil(map["/Applications/Not-Cached.app"])
    }

    func testCachedIconIsStaleFalseWhenLaggingDuplicateMatchesCurrentMtime() throws {
        let (path, older) = try makeFakeBundle()
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: older)
        // The app-update case with a twist: an old light entry lags behind, but the dark variant
        // was re-rendered after the update. The newest-entry rule must read this as fresh — one
        // lagging duplicate must not make the refresh wave re-decode forever.
        let current = older.addingTimeInterval(30)
        try FileManager.default.setAttributes([.modificationDate: current], ofItemAtPath: path)
        IconCacheManager.shared.cacheIcon(solidIcon(.blue), for: path, appearance: .dark, bundleMtime: current)

        XCTAssertFalse(IconCacheManager.shared.cachedIconIsStale(for: path))
    }

    // MARK: - refreshUpdatedAppIcons (scan-time trigger)

    func testRefreshUpdatedAppIconsNoOpWhileLoading() throws {
        // `isLoading` is true by default on a fresh LibraryScanState; the guard must return
        // before scheduling anything, so the assertion right after the call is deterministic.
        let app = Application(
            id: "/Applications/Whatever.app", name: "Whatever", path: "/Applications/Whatever.app",
            icon: nil, installationDate: Date(), isFolder: false, containedApps: nil)
        library.setApplications([app])
        XCTAssertTrue(library.isLoading, "Precondition: a fresh state has not finished loading")

        library.refreshUpdatedAppIcons(["/Applications/Whatever.app"])

        // No cache entry was created and no slot filled — the in-flight scan's own icon pass owns
        // these apps.
        XCTAssertNil(IconCacheManager.shared.cachedBundleMtime(for: app.path))
        XCTAssertNil(library.iconSlot(for: app.path).icon)
    }

    func testRefreshUpdatedAppIconsNoOpForPathNotInIndex() {
        library.isLoading = false
        // A path the live index does not know (removed between scan and refresh) is filtered out.
        library.refreshUpdatedAppIcons(["/Applications/Ghost.app"])
        XCTAssertNil(library.iconSlot(for: "/Applications/Ghost.app").icon)
    }

    func testRefreshUpdatedAppIconsSkipsPathWithRefreshInFlight() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let app = Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil)
        library.setApplications([app])
        library.isLoading = false

        // Hold the on-click check for this path in flight (it registers `pendingIconRefreshPaths`
        // synchronously and clears it when its detached staleness check finishes). The scan-time
        // wave must then skip the path instead of stacking a second decode — the documented
        // dedupe contract. A click that lands while an update refresh runs is exactly this race.
        library.refreshIconIfBundleChanged(onClickPath: path)

        let staleMtime = Date().addingTimeInterval(-10)
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: staleMtime)
        XCTAssertTrue(IconCacheManager.shared.cachedIconIsStale(for: path), "Precondition: entry is stale")

        library.refreshUpdatedAppIcons([path])

        // The wave filtered the path out, so it neither re-decoded nor published an icon. The
        // in-flight click check owns this refresh; once it finishes the pending set clears and a
        // later wave may pick the path up again (that is why nothing here asserts permanence).
        XCTAssertNil(library.iconSlot(for: path).icon, "A second decode must not stack while one is in flight")

        // Drain the in-flight click check before returning: its detached staleness task can still
        // be running when tearDown clears the cache. Poll until it published an icon (the stale
        // entry was refreshed) or gave up because the bundle vanished mid-check — never a fixed
        // sleep, and no assertion on which of those two outcomes wins, since both are contract-
        // legal for this helper test.
        try await waitUntil { library.iconSlot(for: path).icon != nil || !IconCacheManager.shared.cachedIconIsStale(for: path) }
    }

    func testRefreshUpdatedAppIconsForceReloadsStaleIcon() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let app = Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil)
        library.setApplications([app])
        library.isLoading = false

        // Seed a cache entry rendered for an older bundle version (10 s before the real mtime):
        // exactly the state an app update leaves behind.
        let staleMtime = Date().addingTimeInterval(-10)
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: staleMtime)
        XCTAssertTrue(IconCacheManager.shared.cachedIconIsStale(for: path), "Precondition: entry is stale")

        library.refreshUpdatedAppIcons([path])

        // The force reload must re-render the icon and file it under the *current* bundle mtime.
        try await waitUntil {
            IconCacheManager.shared.cachedBundleMtime(for: path) == IconCacheManager.shared.currentBundleModificationTime(for: path)
        }
        XCTAssertEqual(
            IconCacheManager.shared.cachedBundleMtime(for: path),
            IconCacheManager.shared.currentBundleModificationTime(for: path),
            "An updated app's icon must be re-decoded and re-cached immediately, not on the 6-hour sweep")
    }

    // MARK: - recordAppLaunch / refreshIconIfBundleChanged (on-click trigger)

    func testScanTimeWiringRefreshesNewlyUpdatedAppIcons() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let app = Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil)
        library.setApplications([app])
        library.isLoading = false

        // Pin the app's mtime to a known value: `setApplications` seeds the tracker from each
        // app's installationDate, and a scan that re-flags it would mask a broken wiring.
        let pinnedMtime = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as! Date
        library.setApplications([Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: pinnedMtime,
            isFolder: false, containedApps: nil)])

        // Baseline the badge tracker at an older mtime so the next scan flags this app as updated.
        RecentlyUpdatedTracker.shared.detectUpdatedApps(
            currentMtimesByPath: [path: pinnedMtime.addingTimeInterval(-3600)])
        XCTAssertFalse(RecentlyUpdatedTracker.shared.isRecentlyUpdated(path), "Precondition: not yet flagged")

        // Seed a cache entry rendered for that older version — the state an update leaves behind.
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: pinnedMtime.addingTimeInterval(-3600))
        XCTAssertTrue(IconCacheManager.shared.cachedIconIsStale(for: path), "Precondition: entry is stale")

        // Drive the scan-time wiring through `refreshDisplayOrder`, not by calling
        // `refreshUpdatedAppIcons` directly: this is exactly the ordering that used to compute
        // `newlyUpdated` against an already-updated mirror and always get an empty set.
        // `.fileSystemEvent` bypasses the staleness guard so a scan definitely runs, without
        // wiping the cache like "Refresh Now" would.
        await library.refreshDisplayOrder(reason: .fileSystemEvent)

        try await waitUntil {
            IconCacheManager.shared.cachedBundleMtime(for: path) == IconCacheManager.shared.currentBundleModificationTime(for: path)
        }
        XCTAssertEqual(
            IconCacheManager.shared.cachedBundleMtime(for: path),
            IconCacheManager.shared.currentBundleModificationTime(for: path),
            "An app flagged as updated by a scan must have its icon refreshed immediately")
    }

    func testRecordAppLaunchTriggersOnClickIconRefresh() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let app = Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil)
        library.setApplications([app])

        // A stale cached entry, as left behind by an update that landed between scans.
        IconCacheManager.shared.cacheIcon(
            solidIcon(.red), for: path, appearance: .light, bundleMtime: Date().addingTimeInterval(-10))
        XCTAssertTrue(IconCacheManager.shared.cachedIconIsStale(for: path), "Precondition: entry is stale")

        library.recordAppLaunch(at: path)

        try await waitUntil {
            IconCacheManager.shared.cachedBundleMtime(for: path) == IconCacheManager.shared.currentBundleModificationTime(for: path)
        }
        XCTAssertEqual(
            IconCacheManager.shared.cachedBundleMtime(for: path),
            IconCacheManager.shared.currentBundleModificationTime(for: path),
            "Clicking an app whose bundle changed must refresh its icon without waiting for a scan")
    }

    func testRefreshIconIfBundleChangedLeavesFreshIconUntouched() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"

        // Positive control first, with the same setup: a stale entry *does* re-decode and publish.
        // Without this, the negative assertion below could pass for the wrong reason (e.g. the app
        // never reaching `appPathIndex`, so nothing would ever publish to its slot).
        let staleApp = Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil)
        library.setApplications([staleApp])
        XCTAssertNotNil(library.appPathIndex[path], "Precondition: the app is in the live index")

        let staleMtime = Date().addingTimeInterval(-10)
        IconCacheManager.shared.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: staleMtime)
        XCTAssertTrue(IconCacheManager.shared.cachedIconIsStale(for: path), "Precondition: entry is stale")

        let staleSlot = library.iconSlot(for: path)
        let staleBefore = solidIcon(.red)
        staleSlot.icon = staleBefore

        library.refreshIconIfBundleChanged(onClickPath: path)
        try await waitUntil { staleSlot.icon !== staleBefore }
        XCTAssertTrue(IconCacheManager.shared.cachedBundleMtime(for: path) == IconCacheManager.shared.currentBundleModificationTime(for: path),
                      "Control: a stale entry must be re-decoded on click")

        // Now the negative case, same index and slot: cache an entry for the *current* bundle mtime
        // and give the slot a known icon instance. A buggy force-reload-on-every-click would replace
        // it through `applyLoadedIcons` — which this setup proves can publish to this very slot.
        let freshMtime = IconCacheManager.shared.currentBundleModificationTime(for: path)
        XCTAssertNotNil(freshMtime, "Precondition: Calculator.app statable")
        IconCacheManager.shared.cacheIcon(solidIcon(.green), for: path, appearance: .light, bundleMtime: freshMtime!)
        XCTAssertFalse(IconCacheManager.shared.cachedIconIsStale(for: path), "Precondition: entry is fresh")

        let before = solidIcon(.purple)
        staleSlot.icon = before

        library.refreshIconIfBundleChanged(onClickPath: path)

        // The check is negative and timing-bounded by nature: give any (buggy) refresh a short
        // window, then assert the original instance survived.
        try await Task.sleep(nanoseconds: 300_000_000) // 300 ms grace window
        XCTAssertTrue(staleSlot.icon === before, "An unchanged app's icon must not be re-decoded on click")
    }
}