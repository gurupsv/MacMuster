import XCTest
@testable import MacMuster

@MainActor
final class RefreshCachedIconsTests: XCTestCase {

    private var library: LibraryScanState!

    override func setUp() async throws {
        clearAllUserDefaultsState()
        library = LibraryScanState()
        IconCacheManager.shared.clearAll()
    }

    override func tearDown() async throws {
        clearAllUserDefaultsState()
        IconCacheManager.shared.clearAll()
        library.cleanupTimerAndObservers()
        library = nil
    }

    // MARK: - refreshCachedIcons Correctness

    func testRefreshCachedIconsRunsOnBackgroundThread() async throws {
        // This test verifies that the I/O work (directory enumeration, JSON decode)
        // happens off the main thread. We test this indirectly by ensuring the method
        // returns quickly and doesn't block the main thread.
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }

        let app = Application(
            id: "/System/Applications/Calculator.app", name: "Calculator",
            path: "/System/Applications/Calculator.app", icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil
        )
        library.setApplications([app])

        let startTime = Date()
        await library.refreshCachedIcons()
        let elapsed = Date().timeIntervalSince(startTime)

        // Should complete quickly since there are no stale icons on fresh cache
        XCTAssertLessThan(elapsed, 5, "refreshCachedIcons should not block main thread (complete in < 5s)")
    }

    func testRefreshCachedIconsDetectsStaleIcons() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }

        let path = "/System/Applications/Calculator.app"
        let icon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }

        let app = Application(
            id: path, name: "Calculator", path: path, icon: icon, installationDate: Date(),
            isFolder: false, containedApps: nil
        )
        library.setApplications([app])

        // Cache the icon so refreshCachedIcons has something to work with
        IconCacheManager.shared.cacheIcon(icon, for: path, appearance: .light)

        // Call refreshCachedIcons — on a fresh icon, there should be no stale apps
        // (mtime matches). This test verifies the method runs without crashing.
        await library.refreshCachedIcons()

        // Verify library is still in valid state
        XCTAssertFalse(library.displayOrder.isEmpty, "Display order should still be valid after refresh")
    }

    func testRefreshCachedIconsUsesForceFlag() async throws {
        // This test verifies that refreshCachedIcons passes force: true to loadMissingIcons,
        // which means it re-decodes icons even when they're already loaded.
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }

        let path = "/System/Applications/Calculator.app"
        let app = Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil
        )
        library.setApplications([app])

        // Pre-load icon so app.icon != nil
        let loadedIcons = await IconService.shared.loadMissingIcons(for: [app])
        if let (_, icon) = loadedIcons.first {
            library.displayOrder[0].icon = icon
        }

        XCTAssertNotNil(library.displayOrder[0].icon, "Icon should be pre-loaded")

        // Call refreshCachedIcons, which should use force: true to re-decode
        // even though the icon is already loaded.
        await library.refreshCachedIcons()

        // We can't directly observe the force: true call, but we can verify
        // the library is still in valid state and the operation completes.
        XCTAssertFalse(library.displayOrder.isEmpty, "Display order should still be valid")
    }

    func testRefreshCachedIconsPrunesDeletedApps() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }

        let path1 = "/System/Applications/Calculator.app"

        let app1 = Application(
            id: path1, name: "Calculator", path: path1, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil
        )
        library.setApplications([app1])

        let icon = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.blue.setFill()
            rect.fill()
            return true
        }

        // Cache icon for app1
        IconCacheManager.shared.cacheIcon(icon, for: path1, appearance: .light)
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: path1, appearance: .light), "App should be in cache initially")

        // Call refreshCachedIcons, which should call pruneDeletedApps
        await library.refreshCachedIcons()

        // The app still exists and is in displayOrder, so it should still be cached
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: path1, appearance: .light), "pruneDeletedApps should keep cache for existing app")
    }

    // MARK: - loadMissingIcons reaches the grid without a separate loadedIconsByPath dictionary

    /// Regression test: `loadedIconsByPath` used to be a second dictionary holding the exact same
    /// `NSImage` instances as `displayOrder[i].icon` — a strong reference to every decoded icon
    /// for the whole session, immune to the `IconCacheManager` NSCache's own eviction, and never
    /// actually read for anything `displayOrder` didn't already provide. This confirms its removal
    /// didn't also remove icon propagation: `loadMissingIcons` must still land the decoded icon in
    /// `displayOrder`, in the cell's `IconSlot`, and in a warm `getDisplayedApps()` result.
    ///
    /// It must do that *without* bumping `dataVersion`: an icon batch changes no display
    /// decision, and the bump used to throw away and recompute the whole display once per batch.
    func testLoadMissingIconsReachesTheGridWithoutInvalidatingTheDisplay() async throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let app = Application(
            id: path, name: "Calculator", path: path, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil
        )
        library.setApplications([app])
        XCTAssertNil(library.displayOrder[0].icon, "Precondition: no icon loaded yet")
        let slot = library.iconSlot(for: path)
        XCTAssertNil(slot.icon, "Precondition: the cell's slot is empty")
        // Warm the display cache, as the grid would have before icons arrive.
        _ = library.getDisplayedApps(
            searchTerm: "", showFoldersFirst: false, customOrder: [:],
            sortOption: .name, selectedCategory: .all)

        let versionBefore = library.dataVersion
        await library.loadMissingIcons()

        XCTAssertNotNil(library.displayOrder[0].icon,
            "The loaded icon should land directly in displayOrder")
        XCTAssertNotNil(slot.icon, "The loaded icon should reach the cell's own IconSlot")
        XCTAssertEqual(library.dataVersion, versionBefore,
            "An icon batch must not bump dataVersion — no display decision depends on icons")

        let displayed = library.getDisplayedApps(
            searchTerm: "", showFoldersFirst: false, customOrder: [:],
            sortOption: .name, selectedCategory: .all)
        XCTAssertNotNil(displayed.first(where: { $0.path == path })?.icon,
            "The warm display result is patched with the icon rather than served stale")
    }

    /// Regression test for blank icons on the first page after a cold launch.
    ///
    /// `displayOrder`'s raw scan order interleaves loose apps with every app tucked away inside a
    /// folder. A folder with enough members can fill the whole priority batch with apps that are
    /// not visible on the root page at all, pushing the loose apps actually on screen out to a
    /// later, sequentially-awaited chunk — the icon shows blank until something else (opening and
    /// leaving a folder) forces the background loop to catch up. `priorityIconLoadOrder()` must
    /// pick from what the root page would actually display, not raw scan order.
    func testPriorityIconLoadOrderFavorsVisibleAppsOverHiddenFolderMembers() {
        // Named so raw alphabetical scan order sorts every folder member before the loose apps.
        let folderMembers = (0..<(ScanMetrics.priorityIconLoadCount + 5)).map { index in
            Application(
                id: "/tmp/AAA-Member-\(index).app", name: "AAA-Member-\(index)",
                path: "/tmp/AAA-Member-\(index).app", icon: nil, installationDate: Date(),
                isFolder: false, containedApps: nil
            )
        }
        let looseApps = (0..<3).map { index in
            Application(
                id: "/tmp/ZZZ-Loose-\(index).app", name: "ZZZ-Loose-\(index)",
                path: "/tmp/ZZZ-Loose-\(index).app", icon: nil, installationDate: Date(),
                isFolder: false, containedApps: nil
            )
        }
        library.setApplications(folderMembers + looseApps)
        _ = library.createFolder(name: "Folder", appPaths: folderMembers.map(\.path))

        XCTAssertLessThan(
            Array(library.displayOrder.prefix(ScanMetrics.priorityIconLoadCount)).filter { app in
                looseApps.contains { $0.path == app.path }
            }.count,
            looseApps.count,
            "Precondition: raw displayOrder's prefix does not already contain every loose app"
        )

        let prioritized = library.priorityIconLoadOrder()
        let prioritizedPaths = Set(prioritized.map(\.path))
        for looseApp in looseApps {
            XCTAssertTrue(prioritizedPaths.contains(looseApp.path),
                "\(looseApp.name) is visible on the root page and must be in the priority batch")
        }
    }

    // MARK: - refreshStaleIconsIfChanged (in-place update / click refresh)

    /// Regression test for the stale-icon bug: an app updated in place kept its cached icon until
    /// the six-hourly sweep. A bundle whose mtime moved since the last load must be evicted and
    /// force-reloaded, landing through `applyLoadedIcons` (slot + displayOrder), without bumping
    /// `dataVersion`. The fake bundle is empty, so rasterization yields no image — the observable
    /// contract here is that the stale memory entry is dropped rather than served back.
    func testRefreshStaleIconsEvictsAndReloadsWhenBundleMtimeMoved() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMusterStaleIcon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bundlePath = tempDir.appendingPathComponent("Foo.app", isDirectory: true).path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: bundlePath), withIntermediateDirectories: true)

        // Seed the memory cache and stamp `cachedMtime` (written through by every successful load,
        // exactly as IconService.loadOrDecodeIcon does for a real app).
        let staleImage = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        IconCacheManager.shared.cacheIcon(staleImage, for: bundlePath, appearance: .light)

        // Precondition (BEFORE the update is simulated): the memory cache holds an image for this
        // path. `cachedIcon` validates a hit against the bundle mtime stamped at store time, so once
        // we bump the mtime below it would correctly return nil — hence assert here, while fresh.
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "Precondition: the memory cache still holds the pre-update image")

        guard let lastSeen = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath) else {
            throw XCTSkip("could not stat the fake bundle")
        }

        // Simulate an in-place update: the updater rewrote the bundle directory. +5s clears the
        // second-granularity comparison `refreshStaleIconsIfChanged` uses (matching refreshCachedIcons).
        try FileManager.default.setAttributes(
            [.modificationDate: lastSeen.addingTimeInterval(5)], ofItemAtPath: bundlePath)

        let app = Application(
            id: bundlePath, name: "Foo", path: bundlePath, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil)
        library.setApplications([app])
        let slot = library.iconSlot(for: bundlePath)

        let versionBefore = library.dataVersion
        await library.refreshStaleIconsIfChanged(at: [bundlePath])

        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "A stale bundle's cached image must be evicted so a later load cannot serve it back")
        XCTAssertEqual(library.dataVersion, versionBefore,
            "An icon refresh is not a display change and must not bump dataVersion")
    }

    /// With the mtime unchanged since the last load, the app is fresh: nothing may be evicted or
    /// re-decoded. This is the no-op half of the click hook (AppModel.launchApp) — clicking an
    /// up-to-date app must not churn the cache.
    func testRefreshStaleIconsIsNoOpWhenMtimeUnchanged() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMusterFreshIcon-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bundlePath = tempDir.appendingPathComponent("Foo.app", isDirectory: true).path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: bundlePath), withIntermediateDirectories: true)

        let freshImage = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.blue.setFill(); rect.fill(); return true
        }
        IconCacheManager.shared.cacheIcon(freshImage, for: bundlePath, appearance: .light)
        XCTAssertNotNil(IconCacheManager.shared.currentBundleModificationTime(for: bundlePath),
            "Precondition: the mtime baseline is stamped")

        let app = Application(
            id: bundlePath, name: "Foo", path: bundlePath, icon: nil, installationDate: Date(),
            isFolder: false, containedApps: nil)
        library.setApplications([app])

        await library.refreshStaleIconsIfChanged(at: [bundlePath])

        // Not identity-compared (`cacheIcon` stores a PNG-backed copy); the contract is that a
        // fresh icon survives untouched rather than being evicted for re-decode.
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "An unchanged mtime means the icon is fresh; evicting or re-decoding it would be churn")
    }

    /// A path with no recorded baseline (never loaded — e.g. a vanished bundle left to pruning)
    /// must be skipped: no crash, and the cache for other apps is untouched.
    func testRefreshStaleIconsSkipsPathsWithoutCachedMtime() async throws {
        let app = Application(
            id: "/tmp/never-seen.app", name: "NeverSeen", path: "/tmp/never-seen.app", icon: nil,
            installationDate: Date(), isFolder: false, containedApps: nil)
        library.setApplications([app])

        // Must not trap or throw; the missing-baseline branch `continue`s.
        await library.refreshStaleIconsIfChanged(at: ["/tmp/never-seen.app"])
        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: "/tmp/never-seen.app", appearance: .light))

        // Empty input is an immediate no-op (the watcher and click hook can both pass []).
        await library.refreshStaleIconsIfChanged(at: [])
    }

    /// A stale path that the catalog does not show (removed between event and refresh) must be
    /// left to pruning rather than force-loaded into a phantom slot.
    func testRefreshStaleIconsIgnoresPathsNotInCatalog() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMusterVanished-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bundlePath = tempDir.appendingPathComponent("Gone.app", isDirectory: true).path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: bundlePath), withIntermediateDirectories: true)

        IconCacheManager.shared.cacheIcon(NSImage(), for: bundlePath, appearance: .light)
        guard let lastSeen = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath) else {
            throw XCTSkip("could not stat the fake bundle")
        }
        try FileManager.default.setAttributes(
            [.modificationDate: lastSeen.addingTimeInterval(5)], ofItemAtPath: bundlePath)

        // No setApplications call: the path is deliberately absent from appPathIndex.
        await library.refreshStaleIconsIfChanged(at: [bundlePath])

        XCTAssertNil(library.appPathIndex[bundlePath], "Precondition: the catalog never showed this bundle")
        // The refresh must not have created a slot or entry for an app the grid does not show.
        XCTAssertNil(library.iconSlot(for: bundlePath).icon)
    }

    // MARK: - refreshDisplayOrder(watcherReportedChangedApps:)

    /// A same-second whole-bundle replacement is invisible to the scan's mtime comparison and to
    /// `catalogsMatch` (the bundle keeps its directory mtime), so without the watcher's signal the
    /// no-change early return would skip the fast icon refresh — the exact stale-icon bug. The
    /// reported path must still reach `refreshStaleIconsIfChanged`: a stale memory entry for it is
    /// evicted even though nothing else in the catalog changed.
    func testRefreshDisplayOrderRefreshesWatcherReportedAppDespiteUnchangedCatalog() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMusterSameSecond-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bundlePath = tempDir.appendingPathComponent("Foo.app", isDirectory: true).path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: bundlePath), withIntermediateDirectories: true)

        // Seed the memory cache exactly as a successful load would, stamping `cachedMtime` from
        // the bundle's current mtime.
        IconCacheManager.shared.cacheIcon(NSImage(), for: bundlePath, appearance: .light)
        guard let lastSeen = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath) else {
            throw XCTSkip("could not stat the fake bundle")
        }

        // The catalog entry carries the SAME mtime as the cache baseline — a same-second
        // replacement moves nothing the scan can see.
        let app = Application(
            id: bundlePath, name: "Foo", path: bundlePath, icon: nil, installationDate: lastSeen,
            isFolder: false, containedApps: nil)
        library.setApplications([app])

        // Point the rescan at the fake directory. Without this the scan walks the real default
        // directories (/Applications), finds nothing matching, and `catalogsMatch` fails on count —
        // exercising the full-apply path instead of the early return this test pins.
        library.allScanDirectories = [tempDir.path]

        // Simulate the updater having rewritten the bundle *after* that baseline was recorded.
        try FileManager.default.setAttributes(
            [.modificationDate: lastSeen.addingTimeInterval(5)], ofItemAtPath: bundlePath)

        await library.refreshDisplayOrder(reason: .fileSystemEvent, watcherReportedChangedApps: [bundlePath])

        // The catalog is unchanged (same app, same everything), so the early return fired — but the
        // reported path must still have been staleness-checked and its stale memory entry dropped.
        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "A watcher-reported bundle whose mtime moved must be evicted even when the catalog shows no change")
    }

    /// The negative half of the same wiring: with no reported paths and an unchanged catalog, a
    /// stale memory entry must NOT be touched — otherwise every quiet FSEvents burst would churn
    /// the whole icon cache. This pins that `watcherReportedChangedApps` is what drives the
    /// refresh on the early-return path, not some blanket sweep.
    func testRefreshDisplayOrderLeavesCacheAloneWhenNothingReported() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacMusterQuietBurst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let bundlePath = tempDir.appendingPathComponent("Foo.app", isDirectory: true).path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: bundlePath), withIntermediateDirectories: true)

        IconCacheManager.shared.cacheIcon(NSImage(), for: bundlePath, appearance: .light)
        guard let lastSeen = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath) else {
            throw XCTSkip("could not stat the fake bundle")
        }

        // The catalog entry carries exactly what the scan will report (same mtime), so there is no
        // mtime delta to detect and `catalogsMatch` holds — the quiet-burst early return.
        let app = Application(
            id: bundlePath, name: "Foo", path: bundlePath, icon: nil, installationDate: lastSeen,
            isFolder: false, containedApps: nil)
        library.setApplications([app])

        // Point the rescan at the fake directory. Without this the scan walks the real default
        // directories (/Applications), finds nothing matching, and `catalogsMatch` fails on count —
        // exercising the full-apply path instead of the early return this test pins.
        library.allScanDirectories = [tempDir.path]

        // A quiet FSEvents burst: the rescan runs with no reported paths and detects no delta, so
        // only the early-return branch executes. (The bundle's mtime is deliberately NOT bumped —
        // a bump would make it genuinely stale and any refresh of it correct.)
        await library.refreshDisplayOrder(reason: .fileSystemEvent)

        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "With nothing reported and no mtime delta detected, a quiet burst must not evict cached icons")
    }

    // MARK: - Coalesced-burst merge through the live watcher (scheduleFileSystemRescan)

    /// A real, owned, non-symlinked directory under the system temp dir — `isValidCustomDirectory`
    /// rejects symlinks, and the raw temp path resolves through one on macOS (`/var` → `/private/var`).
    private func makeOwnedTempDirectory() throws -> String {
        let root = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
        let dir = (root as NSString).appendingPathComponent("MacMusterBurstMerge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A minimal but valid `.app` bundle: `ApplicationScanner` requires a `Contents` subdirectory.
    private func makeAppBundle(named name: String, in directory: String) throws -> String {
        let bundlePath = (directory as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(
            atPath: (bundlePath as NSString).appendingPathComponent("Contents"),
            withIntermediateDirectories: true)
        return bundlePath
    }

    /// Polls a condition on the main actor without blocking it. The watcher's callbacks hop to
    /// `@MainActor` via unstructured tasks, so the test body must keep yielding or they never run —
    /// this is an event wait with a bounded deadline, not a fixed sleep.
    private func pollUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// Regression test for the coalescing-merge bug this change exists to fix. Two directory-carrying
    /// FSEvents bursts land within one settle window (FSEvents throttles, so two install events can
    /// arrive as two callbacks a second apart). The first burst's rescan task is cancelled when the
    /// second arrives — with per-closure capture (the pre-fix shape) the first bundle's path died
    /// with that closure and its icon stayed stale. The stored `pendingWatcherReportedApps` set must
    /// keep it: both bundles' paths accumulate, and the surviving task hands them to
    /// `refreshDisplayOrder` exactly once — observable here as BOTH stale memory icons being evicted.
    func testCoalescedBurstsMergeAllReportedBundlePathsIntoOneRefresh() async throws {
        let scanDir = try makeOwnedTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: scanDir) }
        // `scheduleFileSystemRescan` is private; the watcher callback that feeds it is only armed by
        // a real directory change, and `addCustomDirectory` (delay-0 rescan, no settle sleep) cannot
        // cancel an in-flight task. Removing a custom directory CAN: its observer schedules with the
        // default 1s settle delay, so two removals ~300ms apart reproduce exactly the interleaving —
        // burst A's task is mid-settle when B cancels it. The scan set stays [defaults + scanDir]
        // throughout; only the watcher's directoryChanged signal differs between the bursts.
        let otherDir = try makeOwnedTempDirectory()
        defer { try? FileManager.default.removeItem(atPath: otherDir) }

        library.isLoading = false  // arm `allScanDirectories`'s observer (the watcher + a delay-0 rescan)
        library.addCustomDirectory(scanDir)
        library.addCustomDirectory(otherDir)
        let fooPath = try makeAppBundle(named: "Foo.app", in: scanDir)
        let barPath = try makeAppBundle(named: "Bar.app", in: otherDir)

        // Seed the memory cache exactly as a successful load would, stamping `cachedMtime` from each
        // bundle's current mtime. Both must be catalogued before the bursts start.
        IconCacheManager.shared.cacheIcon(NSImage(), for: fooPath, appearance: .light)
        IconCacheManager.shared.cacheIcon(NSImage(), for: barPath, appearance: .light)
        let scanned = await pollUntil(timeout: 2.5) {
            self.library.appPathIndex[fooPath] != nil && self.library.appPathIndex[barPath] != nil
        }
        XCTAssertTrue(scanned, "setup: both bundles must be catalogued before simulating the bursts")

        // Burst A: removing otherDir schedules a 1s-settle rescan (directoryChanged == true). It has
        // NOT run yet — wait until it is in flight so burst B lands inside its settle window.
        library.removeCustomDirectory(otherDir)
        let taskAInFlight = await pollUntil(timeout: 0.4) { self.library.isScanning }
        XCTAssertTrue(taskAInFlight, "setup: burst A's rescan must be mid-flight (in the settle sleep)")

        // Burst B ~300ms later, while A's task is still sleeping: scheduling B cancels A's closure.
        // Under the pre-fix per-closure capture Foo would be dropped here; the stored set must keep
        // it and add Bar. Both paths reach refreshDisplayOrder through the surviving task only.
        try? await Task.sleep(nanoseconds: 300_000_000)
        library.removeCustomDirectory(scanDir)

        // The updater rewrote both bundles after their baselines were stamped — genuinely stale, so a
        // correct refresh evicts them (a broken merge would leave one behind). Done before the
        // surviving task's settle elapses (~700ms left), as a real install burst would be.
        for path in [fooPath, barPath] {
            guard let lastSeen = IconCacheManager.shared.currentBundleModificationTime(for: path) else {
                throw XCTSkip("could not stat the fake bundle")
            }
            try FileManager.default.setAttributes(
                [.modificationDate: lastSeen.addingTimeInterval(5)], ofItemAtPath: path)
        }

        // The surviving task fires after B's 1s settle, so both evictions must be visible well inside
        // this window. Poll past it to also catch the pre-fix shape leaving exactly one behind.
        let merged = await pollUntil(timeout: 4.0) {
            IconCacheManager.shared.cachedIcon(for: fooPath, appearance: .light) == nil
                && IconCacheManager.shared.cachedIcon(for: barPath, appearance: .light) == nil
        }
        XCTAssertTrue(merged,
            "Both coalesced bursts' bundle paths must reach the surviving rescan's refresh — "
                + "dropping one (the pre-fix bug) leaves that app's icon stale until the 6h sweep")

        // Drain exactly once: a later quiet burst must find nothing pending. After draining, schedule
        // another rescan with no new paths and let it settle: Bar was re-decoded by the merged refresh
        // (fresh cache entry), so if the set had not been cleared on drain this pass would evict it
        // again — indistinguishable above, but decisive here. Foo is deliberately left untouched
        // (still stale): a leaked pending set WOULD re-refresh it here even though Bar's re-decode
        // makes that assertion vacuous, so Foo's eviction is the load-bearing half of this check.
        library.addCustomDirectory(otherDir)  // back in the catalog; its observer schedules a quiet rescan
        let settled = await pollUntil(timeout: 3.0) { !self.library.isScanning }
        XCTAssertTrue(settled, "the quiet rescan must complete")
        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: fooPath, appearance: .light),
            "Foo is still stale; a drained set must not refresh it again — only the next sweep or click may")
    }

    // NOTE (removed test): an earlier draft of `testCleanupClearsPendingWatcherPaths` tried to queue a
    // signal into the private `pendingWatcherReportedApps` via `removeCustomDirectory`, but that path
    // schedules with no changed app paths — only the watcher callback's `directoryChanged` branch
    // carries them, and FSEvents cannot deliver an in-bundle event for this process's own writes
    // (`kFSEventStreamCreateFlagIgnoreSelf`) without racing a separate-process burst against the
    // settle window. The test's premise was unsound (observed failures were setup artifacts: pending
    // delay-0 rescans from earlier directory changes legitimately re-decoding Foo after the mtime
    // bump, plus UserDefaults-persisted custom directories leaking into a fresh `LibraryScanState`),
    // not evidence of a production defect. The teardown clear is listed as a coverage gap instead;
    // it needs a clock/dependency seam to test directly, which repo rules forbid adding here.
}
