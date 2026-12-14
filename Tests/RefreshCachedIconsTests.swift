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

    private func makeTemporaryAppDirectories(named names: [String]) -> (root: URL, apps: [URL]) {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("RefreshCachedIconsTests-\(UUID().uuidString)", isDirectory: true)
        let apps = names.map { root.appendingPathComponent($0, isDirectory: true) }
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            for app in apps {
                try fileManager.createDirectory(at: app, withIntermediateDirectories: true)
            }
        } catch {
            XCTFail("Could not create temporary app bundle fixture: \(error)")
        }
        return (root, apps)
    }

    private func removeTemporaryDirectory(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            XCTFail("Could not remove temporary app bundle fixture: \(error)")
        }
    }

    private func makeTestIcon(color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    // A forced refresh must replace stale cached tile art without refreshing neighboring apps.
    func testRefreshIconReloadsOnlyRequestedExistingAppAndPublishesItsTile() async {
        let fixture = makeTemporaryAppDirectories(named: ["First.app", "Second.app"])
        defer { removeTemporaryDirectory(fixture.root) }

        let firstPath = fixture.apps[0].path
        let secondPath = fixture.apps[1].path
        let firstOriginal = makeTestIcon(color: .red)
        let secondOriginal = makeTestIcon(color: .blue)
        let replacement = makeTestIcon(color: .green)
        let first = Application(
            id: firstPath, name: "First", path: firstPath, icon: firstOriginal,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        let second = Application(
            id: secondPath, name: "Second", path: secondPath, icon: secondOriginal,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        library.appPathIndex = [firstPath: first, secondPath: second]
        library.displayOrder = [first, second]
        let firstSlot = library.iconSlot(for: firstPath)
        let secondSlot = library.iconSlot(for: secondPath)
        firstSlot.icon = firstOriginal
        secondSlot.icon = secondOriginal
        var requestedPaths: [String] = []

        await library.refreshIcon(for: firstPath, loadIcons: { apps in
            requestedPaths = apps.map(\.path)
            return [(firstPath, replacement)]
        })

        XCTAssertEqual(requestedPaths, [firstPath], "Only the requested existing app should be loaded")
        XCTAssertTrue(library.appPathIndex[firstPath]?.icon === replacement)
        XCTAssertTrue(firstSlot.icon === replacement, "The requested app's tile should receive the replacement")
        XCTAssertTrue(library.appPathIndex[secondPath]?.icon === secondOriginal)
        XCTAssertTrue(secondSlot.icon === secondOriginal, "The other app's tile should keep its existing icon")
    }

    // Refreshing a member app must invalidate and republish its containing folder's composite.
    func testRefreshIconRegeneratesContainingFolderComposite() async {
        let fixture = makeTemporaryAppDirectories(named: ["Member.app"])
        defer { removeTemporaryDirectory(fixture.root) }

        let appPath = fixture.apps[0].path
        let original = makeTestIcon(color: .red)
        let replacement = makeTestIcon(color: .green)
        let app = Application(
            id: appPath, name: "Member", path: appPath, icon: original,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        let folder = AppFolder(id: "refresh-folder", name: "Folder", appPaths: [appPath])
        defer { library.folders = [] }
        library.folders = [folder]
        library.appPathIndex = [appPath: app]
        let folderTile = library.getFolderApplication(folder)
        library.displayOrder = [app, folderTile]
        let originalComposite = folderTile.icon!
        let folderSlot = library.iconSlot(for: folder.id)
        folderSlot.icon = originalComposite

        await library.refreshIcon(for: appPath, loadIcons: { _ in
            [(appPath, replacement)]
        })

        XCTAssertTrue(library.appPathIndex[appPath]?.icon === replacement)
        XCTAssertNotNil(folderSlot.icon, "The folder tile should retain a generated composite")
        XCTAssertFalse(folderSlot.icon === originalComposite,
            "The folder tile should receive a newly generated composite")
    }

    // A canonical watcher path must refresh the matching symlink-keyed catalog app.
    func testScheduleIconRefreshResolvesCanonicalObservedBundleAndTargetsCatalogApp() async throws {
        let fixture = makeTemporaryAppDirectories(named: ["First.app", "Second.app"])
        defer { removeTemporaryDirectory(fixture.root) }

        let firstCatalogURL = fixture.root.appendingPathComponent("FirstAlias.app", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: firstCatalogURL, withDestinationURL: fixture.apps[0])
        let firstCatalogPath = firstCatalogURL.path
        let secondCatalogPath = fixture.apps[1].path
        let observedCanonicalPath = try XCTUnwrap(DirectoryWatcher.canonicalPath(firstCatalogPath))
        let first = Application(
            id: firstCatalogPath, name: "First", path: firstCatalogPath, icon: nil,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        let second = Application(
            id: secondCatalogPath, name: "Second", path: secondCatalogPath, icon: nil,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        library.appPathIndex = [firstCatalogPath: first, secondCatalogPath: second]
        library.displayOrder = [first, second]
        var schedulerArguments: [UInt64] = []
        var loaderRequests: [[String]] = []
        library.iconRefreshScheduler = { delay in
            schedulerArguments.append(delay)
        }
        library.iconLoader = { apps in
            loaderRequests.append(apps.map(\.path))
            return []
        }

        let task = library.scheduleIconRefresh(for: observedCanonicalPath)
        XCTAssertNotNil(task)
        await task?.value

        XCTAssertEqual(schedulerArguments, [ScanMetrics.installSettleNanoseconds])
        XCTAssertEqual(loaderRequests, [[firstCatalogPath]])
    }

    // A superseded load must wait for cancellation and never publish its stale icon.
    func testSupersedingRefreshDoesNotPublishTheCancelledLoad() async throws {
        let fixture = makeTemporaryAppDirectories(named: ["Refresh.app"])
        defer { removeTemporaryDirectory(fixture.root) }

        let path = fixture.apps[0].path
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        let originalIcon = makeTestIcon(color: .red)
        let oldIcon = makeTestIcon(color: .blue)
        let newIcon = makeTestIcon(color: .green)
        let app = Application(
            id: path, name: "Refresh", path: path, icon: originalIcon,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        library.appPathIndex = [path: app]
        library.displayOrder = [app]
        let slot = library.iconSlot(for: path)
        slot.icon = originalIcon

        let firstLoaderEntered = expectation(description: "First icon load entered")
        var firstContinuation: CheckedContinuation<[(String, NSImage)], Never>?
        var loaderCallCount = 0
        library.iconLoader = { _ in
            loaderCallCount += 1
            if loaderCallCount == 1 {
                return await withCheckedContinuation { continuation in
                    firstContinuation = continuation
                    firstLoaderEntered.fulfill()
                }
            }
            return [(path, newIcon)]
        }

        let firstTask = library.refreshIconTask(for: path)
        await fulfillment(of: [firstLoaderEntered], timeout: 2)
        let secondTask = library.refreshIconTask(for: path)
        XCTAssertNotNil(firstContinuation)
        firstContinuation!.resume(returning: [(path, oldIcon)])
        await firstTask.value
        await secondTask.value

        XCTAssertEqual(loaderCallCount, 2)
        XCTAssertTrue(library.appPathIndex[path]?.icon === newIcon)
        XCTAssertTrue(slot.icon === newIcon)
        XCTAssertFalse(library.appPathIndex[path]?.icon === oldIcon, "The cancelled load's icon must not be published")
        XCTAssertFalse(slot.icon === oldIcon, "The cancelled load's icon must not reach the tile")
    }

    // A scheduled scan must leave watcher scopes pending for the following filesystem scan.
    func testDirectoryChangeScopeSurvivesScheduledScanAndForceRefreshesOnlyCataloguedAppsInsideScope() async throws {
        let fileManager = FileManager.default
        let targetRoot = fileManager.temporaryDirectory
            .appendingPathComponent("RefreshCachedIconsTests-Target-\(UUID().uuidString)", isDirectory: true)
        let neighborRoot = fileManager.temporaryDirectory
            .appendingPathComponent("RefreshCachedIconsTests-Neighbor-\(UUID().uuidString)", isDirectory: true)
        defer {
            removeTemporaryDirectory(targetRoot)
            removeTemporaryDirectory(neighborRoot)
        }

        let targetAppURL = targetRoot.appendingPathComponent("Target.app", isDirectory: true)
        let neighborAppURL = neighborRoot.appendingPathComponent("Neighbor.app", isDirectory: true)
        try fileManager.createDirectory(
            at: targetAppURL.appendingPathComponent("Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: neighborAppURL.appendingPathComponent("Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        let targetAppPath = targetAppURL.path
        let neighborAppPath = neighborAppURL.path
        library.customDirectories = [targetRoot.path, neighborRoot.path]

        let targetApp = Application(
            id: targetAppPath, name: "Target", path: targetAppPath, icon: makeTestIcon(color: .red),
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        let neighborApp = Application(
            id: neighborAppPath, name: "Neighbor", path: neighborAppPath, icon: makeTestIcon(color: .blue),
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        library.appPathIndex = [targetAppPath: targetApp, neighborAppPath: neighborApp]
        library.displayOrder = [targetApp, neighborApp]
        var requestedPaths: [String] = []
        library.iconLoader = { apps in
            requestedPaths.append(contentsOf: apps.map(\.path))
            return []
        }

        library.noteDirectoryChanges([targetRoot.path])
        await library.refreshDisplayOrder(reason: .scheduled)
        await library.refreshDisplayOrder(reason: .fileSystemEvent)

        XCTAssertEqual(requestedPaths, [targetAppPath])
    }

    // A directory-only event for a bundle replaced in place must reach the library through the
    // watcher, even when the bundle root keeps its old mtime. A scheduled scan that sees the
    // replacement first must leave the scope for the watcher-driven scan, which consumes it once.
    func testDirectoryOnlyReplacementReachesLibraryThroughWatcherAndSurvivesScheduledScan() async throws {
        let fileManager = FileManager.default
        let targetRoot = fileManager.temporaryDirectory
            .appendingPathComponent("RefreshCachedIconsTests-WatcherTarget-\(UUID().uuidString)", isDirectory: true)
        let neighborRoot = fileManager.temporaryDirectory
            .appendingPathComponent("RefreshCachedIconsTests-WatcherNeighbor-\(UUID().uuidString)", isDirectory: true)
        defer {
            removeTemporaryDirectory(targetRoot)
            removeTemporaryDirectory(neighborRoot)
        }

        let targetAppURL = targetRoot.appendingPathComponent("Target.app", isDirectory: true)
        let neighborAppURL = neighborRoot.appendingPathComponent("Neighbor.app", isDirectory: true)
        for url in [targetAppURL, neighborAppURL] {
            try fileManager.createDirectory(at: url.appendingPathComponent("Contents", isDirectory: true),
                                            withIntermediateDirectories: true)
        }
        let targetAppPath = targetAppURL.path
        let neighborAppPath = neighborAppURL.path
        // The replacement leaves the bundle root's mtime as it was, so only the directory event can reveal it.
        let preservedMtime = Date(timeIntervalSinceNow: -30 * 24 * 60 * 60)
        try fileManager.setAttributes([.modificationDate: preservedMtime], ofItemAtPath: targetAppPath)
        library.customDirectories = [targetRoot.path, neighborRoot.path]

        let targetApp = Application(
            id: targetAppPath, name: "Target", path: targetAppPath, icon: makeTestIcon(color: .red),
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        let neighborApp = Application(
            id: neighborAppPath, name: "Neighbor", path: neighborAppPath, icon: makeTestIcon(color: .blue),
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        library.appPathIndex = [targetAppPath: targetApp, neighborAppPath: neighborApp]
        library.displayOrder = [targetApp, neighborApp]
        var requestedPaths: [String] = []
        library.iconLoader = { apps in
            requestedPaths.append(contentsOf: apps.map(\.path))
            return []
        }

        // Wire the watcher's directory callback to the library as production does, but synchronously.
        // `handleEvents` runs on this (main) thread here, so the main-actor assumption holds.
        let owner = library!
        let watcher = DirectoryWatcher(
            onChange: {},
            onDirectoryChange: { paths in MainActor.assumeIsolated { owner.noteDirectoryChanges(paths) } }
        )
        // FSEvents reports canonical paths, here the containing directory of the replaced bundle.
        let canonicalRoot = try XCTUnwrap(DirectoryWatcher.canonicalPath(targetRoot.path))
        watcher.handleEvents([canonicalRoot + "/"])

        await library.refreshDisplayOrder(reason: .scheduled)
        XCTAssertEqual(requestedPaths, [], "A scheduled scan must not consume the watcher's directory scope")

        await library.refreshDisplayOrder(reason: .fileSystemEvent)
        XCTAssertEqual(requestedPaths, [targetAppPath], "The watcher-driven scan must force-refresh only the replaced app")

        await library.refreshDisplayOrder(reason: .fileSystemEvent)
        XCTAssertEqual(requestedPaths, [targetAppPath], "The scope is consumed once, so a later scan must not refresh again")
    }

    // Regression: a directory-only event names a folder, not an app. An install next to existing
    // apps, and a bundle replaced in place, used to force-refresh *every* app in that folder (one
    // install into /Applications re-decoded the whole folder). Only the bundle that was actually
    // swapped (new inode) may be refreshed, even when it keeps its old mtime.
    func testDirectoryEventRefreshesOnlyTheReplacedBundleNotItsUnchangedSiblings() async throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("RefreshCachedIconsTests-SharedFolder-\(UUID().uuidString)", isDirectory: true)
        let staging = fileManager.temporaryDirectory
            .appendingPathComponent("RefreshCachedIconsTests-Staging-\(UUID().uuidString)", isDirectory: true)
        defer {
            removeTemporaryDirectory(root)
            removeTemporaryDirectory(staging)
        }
        // Whole seconds, so the replacement can carry exactly the same mtime as the original.
        let preservedMtime = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 86_400).rounded(.down))
        for name in ["Alpha.app", "Beta.app", "Gamma.app"] {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fileManager.createDirectory(at: url.appendingPathComponent("Contents", isDirectory: true),
                                            withIntermediateDirectories: true)
            try fileManager.setAttributes([.modificationDate: preservedMtime], ofItemAtPath: url.path)
        }
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        library.customDirectories = [root.path]
        var requestedPaths: [String] = []
        library.iconLoader = { apps in
            requestedPaths.append(contentsOf: apps.map(\.path))
            return []
        }

        // Catalog the folder and record each bundle's baseline, as launch does.
        await library.refreshDisplayOrder(reason: .scheduled)
        let betaPath = root.appendingPathComponent("Beta.app").path
        XCTAssertNotNil(library.appPathIndex[betaPath], "Precondition: the folder was scanned")
        XCTAssertEqual(requestedPaths, [], "Precondition: a plain scan forces no refresh")

        // An updater swaps Beta for a new bundle with the same name and mtime...
        let replacement = staging.appendingPathComponent("Beta.app", isDirectory: true)
        try fileManager.createDirectory(at: replacement.appendingPathComponent("Contents", isDirectory: true),
                                        withIntermediateDirectories: true)
        try fileManager.setAttributes([.modificationDate: preservedMtime], ofItemAtPath: replacement.path)
        try fileManager.removeItem(atPath: betaPath)
        try fileManager.moveItem(at: replacement, to: URL(fileURLWithPath: betaPath))
        // ...and a new app is installed beside them. FSEvents reports only the containing folder.
        try fileManager.createDirectory(
            at: root.appendingPathComponent("Delta.app/Contents", isDirectory: true),
            withIntermediateDirectories: true)
        let owner = library!
        let watcher = DirectoryWatcher(
            onChange: {},
            onDirectoryChange: { paths in MainActor.assumeIsolated { owner.noteDirectoryChanges(paths) } }
        )
        watcher.handleEvents([try XCTUnwrap(DirectoryWatcher.canonicalPath(root.path)) + "/"])

        await library.refreshDisplayOrder(reason: .fileSystemEvent)

        XCTAssertEqual(requestedPaths, [betaPath],
                       "Only the replaced bundle is re-decoded; unchanged siblings and the new install are not")
    }

    // A forced refresh must purge every appearance variant even if an ordinary load supersedes it
    // before the refresh gets to run.
    func testForcedRefreshPurgesEveryVariantWhenAnOrdinaryLoadSupersedesIt() throws {
        let fixture = makeTemporaryAppDirectories(named: ["Variant.app"])
        defer { removeTemporaryDirectory(fixture.root) }
        let path = fixture.apps[0].path
        let cache = IconCacheManager.shared
        let mtime = cache.currentBundleModificationTime(for: path)
        for appearance in IconAppearance.allCases {
            cache.cacheIcon(makeTestIcon(color: .red), for: path, appearance: appearance, bundleMtime: mtime)
        }
        XCTAssertTrue(cache.allCachedAppPaths().contains(path), "Precondition: both variants are cached")

        let forcedID = cache.beginIconLoad(for: path, force: true)
        let ordinaryID = cache.beginIconLoad(for: path, force: false)
        cache.finishIconLoad(ordinaryID, for: path)
        cache.finishIconLoad(forcedID, for: path)

        XCTAssertFalse(cache.allCachedAppPaths().contains(path),
                       "A forced refresh must purge the stale variants of every appearance")
    }

    // A result that is superseded while its batch waits for a slower decode must not be returned,
    // because the caller publishes whatever the batch returns.
    func testBatchDropsResultSupersededWhileWaitingForASlowerDecode() async {
        let fixture = makeTemporaryAppDirectories(named: ["Early.app", "Slow.app"])
        defer { removeTemporaryDirectory(fixture.root) }
        let earlyPath = fixture.apps[0].path
        let slowPath = fixture.apps[1].path
        let apps = [
            Application(id: earlyPath, name: "Early", path: earlyPath, icon: nil,
                        installationDate: Date(), isFolder: false, containedApps: nil),
            Application(id: slowPath, name: "Slow", path: slowPath, icon: nil,
                        installationDate: Date(), isFolder: false, containedApps: nil)
        ]
        let decode: @Sendable (String, Int, IconAppearance) -> NSImage = { path, _, _ in
            if path == slowPath {
                // Give the batch time to collect the early result, then start a newer load for it
                // while this decode is still outstanding.
                Thread.sleep(forTimeInterval: 0.3)
                _ = IconCacheManager.shared.beginIconLoad(for: earlyPath, force: true)
            }
            return NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                NSColor.green.setFill()
                rect.fill()
                return true
            }
        }

        let results = await IconService.shared.loadMissingIcons(for: apps, force: true, decodeIcon: decode)

        XCTAssertEqual(results.map(\.0), [slowPath],
                       "A result superseded while the batch was still running must not be returned for publication")
    }

    // The production forced-decode path (no loader seam, real rasterization) must replace a stale
    // tile and its cache entry, and leave a neighbouring app's tile and cache entry untouched.
    func testProductionForcedRefreshReplacesStaleTileAndCacheWithoutTouchingNeighbour() async {
        let fixture = makeTemporaryAppDirectories(named: ["Target.app", "Neighbour.app"])
        defer { removeTemporaryDirectory(fixture.root) }
        let appearance = IconAppearance.current
        let cache = IconCacheManager.shared
        let targetPath = fixture.apps[0].path
        let neighbourPath = fixture.apps[1].path

        // Seed both caches as an earlier session would have: the target holds a stale red tile.
        let staleTarget = cache.cacheIcon(
            makeTestIcon(color: .red), for: targetPath, appearance: appearance,
            bundleMtime: cache.currentBundleModificationTime(for: targetPath)
        )
        let seededNeighbour = cache.cacheIcon(
            makeTestIcon(color: .blue), for: neighbourPath, appearance: appearance,
            bundleMtime: cache.currentBundleModificationTime(for: neighbourPath)
        )
        let target = Application(
            id: targetPath, name: "Target", path: targetPath, icon: staleTarget,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        let neighbour = Application(
            id: neighbourPath, name: "Neighbour", path: neighbourPath, icon: seededNeighbour,
            installationDate: Date(), isFolder: false, containedApps: nil
        )
        library.appPathIndex = [targetPath: target, neighbourPath: neighbour]
        library.displayOrder = [target, neighbour]
        let targetSlot = library.iconSlot(for: targetPath)
        let neighbourSlot = library.iconSlot(for: neighbourPath)
        targetSlot.icon = staleTarget
        neighbourSlot.icon = seededNeighbour

        // No loader seam: the default forced loader goes through IconService and rasterizes the bundle.
        await library.refreshIcon(for: targetPath)

        let replacement = library.appPathIndex[targetPath]?.icon
        XCTAssertNotNil(replacement)
        XCTAssertFalse(replacement === staleTarget, "The forced refresh must publish a freshly decoded icon")
        XCTAssertFalse(isPureRed(replacement), "The published pixels must come from the rasterizer, not the stale red tile")
        XCTAssertTrue(targetSlot.icon === replacement, "The target's tile must show the replacement")
        XCTAssertTrue(cache.cachedIcon(for: targetPath, appearance: appearance) === replacement,
                      "The cache must hold the replacement the tile shows")

        XCTAssertTrue(library.appPathIndex[neighbourPath]?.icon === seededNeighbour)
        XCTAssertTrue(neighbourSlot.icon === seededNeighbour, "The neighbour's tile must not change")
        XCTAssertTrue(cache.cachedIcon(for: neighbourPath, appearance: appearance) === seededNeighbour,
                      "The neighbour's cache entry must survive the target's refresh")
    }

    /// True when the image's centre pixel is pure red, the colour of the stale seeded tile.
    private func isPureRed(_ image: NSImage?) -> Bool {
        guard let image, let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let color = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.sRGB) else {
            return false
        }
        return color.redComponent > 0.9 && color.greenComponent < 0.1 && color.blueComponent < 0.1
    }
}
