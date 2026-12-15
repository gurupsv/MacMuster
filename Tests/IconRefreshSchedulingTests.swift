import XCTest
@testable import MacMuster

@MainActor
private final class DecodeLog {
    var paths: [String] = []
}

/// Covers when an app's icon is re-decoded: on launch (only if the cache is stale), and when a
/// bundle change is observed (debounced per app and always forced). The loader is stubbed to count
/// decodes; the stub also wraps the real `IconService` where the test needs a real cache write.
@MainActor
final class IconRefreshSchedulingTests: XCTestCase {

    private var library: LibraryScanState!
    private var root: URL!
    private var openedURLs: [URL] = []
    private var originalOpener: ((URL, NSWorkspace.OpenConfiguration,
                                  @escaping @Sendable (NSRunningApplication?, Error?) -> Void) -> Void)?

    override func setUp() async throws {
        // Every launch in this suite goes through a stub. A fixture bundle exists on disk, so a real
        // launch would reach LaunchServices and raise a "File Not Found" alert that needs a click.
        openedURLs = []
        originalOpener = ApplicationService.shared.opener
        ApplicationService.shared.opener = { [weak self] url, _, completion in
            self?.openedURLs.append(url)
            completion(nil, nil)
        }
        clearAllUserDefaultsState()
        IconCacheManager.shared.clearAll()
        library = LibraryScanState()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconRefreshScheduling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let originalOpener { ApplicationService.shared.opener = originalOpener }
        library.cleanupTimerAndObservers()
        library = nil
        try? FileManager.default.removeItem(at: root)
        IconCacheManager.shared.clearAll()
        clearAllUserDefaultsState()
    }

    // MARK: - Fixtures

    private func makeBundle(_ name: String) throws -> Application {
        let path = root.appendingPathComponent("\(name).app", isDirectory: true).path
        try FileManager.default.createDirectory(
            atPath: path + "/Contents", withIntermediateDirectories: true)
        return Application(id: path, name: name, path: path, icon: nil,
                           installationDate: Date(), isFolder: false, containedApps: nil)
    }

    private func solidIcon(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 24, height: 24), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    /// Installs a loader that records each decode request, then delegates to the real service so the
    /// cache is written the way production writes it.
    private func recordDecodes() -> DecodeLog {
        let log = DecodeLog()
        library.iconLoader = { apps in
            log.paths.append(contentsOf: apps.map(\.path))
            return await IconService.shared.loadMissingIcons(for: apps, force: true)
        }
        return log
    }

    // MARK: - Launch refresh is staleness-gated

    func testLaunchOnFreshCacheDoesNotDecode() async throws {
        let app = try makeBundle("Fresh")
        library.setApplications([app])
        IconCacheManager.shared.cacheIcon(solidIcon(.cyan), for: app.path, appearance: IconAppearance.current)
        let decodes = recordDecodes()

        await library.refreshIconIfStaleTask(for: app.path).value

        XCTAssertEqual(decodes.paths, [],
            "An unchanged bundle with a valid cache entry must cost a stat and a cache hit, not a decode")
    }

    func testLaunchOnStaleCacheDecodesOnceAndRestampsTheCache() async throws {
        let app = try makeBundle("Stale")
        library.setApplications([app])
        // An entry stamped with an older mtime than the bundle's current one is stale.
        IconCacheManager.shared.cacheIcon(solidIcon(.cyan), for: app.path,
                                          appearance: IconAppearance.current,
                                          bundleMtime: Date(timeIntervalSinceNow: -3_600))
        let decodes = recordDecodes()

        await library.refreshIconIfStaleTask(for: app.path).value

        XCTAssertEqual(decodes.paths, [app.path], "A stale entry is decoded exactly once")
        XCTAssertNotNil(library.displayOrder.first?.icon, "The fresh icon is published to the tile")
        XCTAssertTrue(IconCacheManager.shared.isCachedIconFresh(for: app.path, appearance: IconAppearance.current),
            "The re-decode re-stamps the cache, so the next launch is free again")
    }

    func testLaunchDuringPendingForcedRefreshJoinsItInsteadOfDecodingAgain() async throws {
        let app = try makeBundle("Pending")
        library.setApplications([app])
        // The cache looks fresh, yet a forced refresh is already queued. A forced refresh exists
        // because a nested `.icns` rewrite does not move the root mtime, so the cache cannot be trusted.
        IconCacheManager.shared.cacheIcon(solidIcon(.cyan), for: app.path, appearance: IconAppearance.current)
        let decodes = recordDecodes()

        let forced = library.refreshIconTask(for: app.path)
        let launch = library.refreshIconIfStaleTask(for: app.path)
        await forced.value
        await launch.value

        XCTAssertEqual(decodes.paths, [app.path],
            "The launch joins the pending forced refresh: one decode, not zero and not two")
    }

    // MARK: - Bundle-change refresh

    func testBundleChangeBurstCoalescesIntoOneRefreshPerApp() async throws {
        let first = try makeBundle("First")
        let second = try makeBundle("Second")
        library.setApplications([first, second])
        // Shortens the settle window; the debounce itself is what this test exercises.
        library.iconRefreshScheduler = { _ in try? await Task.sleep(nanoseconds: 50_000_000) }
        let decodes = recordDecodes()

        // An updater rewriting many files: twenty events for one app, one for another, all inside
        // one settle window. Each event cancels the one before it.
        var scheduled: [Task<Void, Never>?] = []
        for _ in 0..<20 { scheduled.append(library.scheduleIconRefresh(for: first.path)) }
        scheduled.append(library.scheduleIconRefresh(for: second.path))
        for task in scheduled { await task?.value }

        XCTAssertEqual(decodes.paths.sorted(), [first.path, second.path].sorted(),
            "One decode per affected app, however many events arrived")
    }

    func testBundleChangeRefreshDecodesEvenWhenTheCacheLooksFresh() async throws {
        let app = try makeBundle("Forced")
        library.setApplications([app])
        IconCacheManager.shared.cacheIcon(solidIcon(.magenta), for: app.path, appearance: IconAppearance.current)
        let decodes = recordDecodes()

        await library.refreshIconTask(for: app.path).value

        XCTAssertEqual(decodes.paths, [app.path],
            "A bundle-change refresh bypasses the cache: the root mtime does not move when a nested .icns changes")
    }

    func testCleanupCancelsPendingBundleRefresh() async throws {
        let app = try makeBundle("Cancelled")
        library.setApplications([app])
        library.iconRefreshScheduler = { _ in try? await Task.sleep(nanoseconds: 100_000_000) }
        let decodes = recordDecodes()

        let scheduled = library.scheduleIconRefresh(for: app.path)
        library.cleanupTimerAndObservers()
        await scheduled?.value

        XCTAssertEqual(decodes.paths, [], "Teardown must not leave a refresh scheduled")
    }

    func testRefreshSkipsAppsThatNoLongerExist() async throws {
        let app = try makeBundle("Gone")
        library.setApplications([app])
        try FileManager.default.removeItem(atPath: app.path)
        let decodes = recordDecodes()

        await library.refreshIconTask(for: app.path).value

        XCTAssertEqual(decodes.paths, [], "A bundle deleted during the settle delay must not be decoded")
        XCTAssertNil(library.displayOrder.first?.icon,
            "...and must not be replaced by a generic icon")
    }
}
