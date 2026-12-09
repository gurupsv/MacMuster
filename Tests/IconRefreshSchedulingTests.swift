import XCTest
@testable import MacMuster

/// Covers how icon refreshes are triggered: launch (staleness-gated), bundle events (debounced,
/// forced), and which watcher events are allowed to cause either.
@MainActor
final class IconRefreshSchedulingTests: XCTestCase {

    private var library: LibraryScanState!
    private var root: URL!
    private var openedURLs: [URL] = []

    override func setUp() async throws {
        // Every launch in this suite goes through a stub: a real-but-bogus bundle handed to
        // LaunchServices raises a "File Not Found" alert that needs a human click.
        openedURLs = []
        ApplicationService.shared.opener = { [weak self] url, completion in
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
        ApplicationService.shared.opener = ApplicationService.defaultOpener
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

    // MARK: - Launch refresh is staleness-gated

    func testLaunchRefreshSkipsDecodeWhenCachedIconIsFresh() async throws {
        let app = try makeBundle("Fresh")
        library.setApplications([app])
        IconCacheManager.shared.cacheIcon(solidIcon(.cyan), for: app.path, appearance: IconAppearance.current)

        await library.refreshIconIfStale(for: app.path)

        XCTAssertNil(library.displayOrder.first?.icon,
            "A fresh cache entry means nothing is decoded or published on launch")
    }

    func testLaunchRefreshRedecodesWhenBundleChangedSinceCaching() async throws {
        let app = try makeBundle("Stale")
        library.setApplications([app])
        let staleMtime = Date(timeIntervalSinceNow: -3_600)
        IconCacheManager.shared.cacheIcon(solidIcon(.cyan), for: app.path,
                                          appearance: IconAppearance.current, bundleMtime: staleMtime)

        await library.refreshIconIfStale(for: app.path)

        XCTAssertNotNil(library.displayOrder.first?.icon, "A stale entry is re-decoded and published")
        XCTAssertTrue(IconCacheManager.shared.isCachedIconFresh(
            for: app.path, appearance: IconAppearance.current),
            "The re-decode re-stamps the cache for the current bundle")
    }

    // MARK: - Launch wiring (both routes)

    func testKeyboardLaunchRequestsAnIconRefresh() async throws {
        let app = try makeBundle("Keyboard")
        library.setApplications([app])
        let navigation = NavigationSelection()
        navigation.library = library
        let requested = expectation(description: "launch icon refresh requested")
        library.iconRefreshObserver = { paths, source in
            if paths == [app.path], source == .launch { requested.fulfill() }
        }

        navigation.selectedAppIndex = 0
        XCTAssertTrue(navigation.launchSelectedApp())

        await fulfillment(of: [requested], timeout: 5)
        XCTAssertEqual(openedURLs.map(\.path), [app.path], "The launch reached the stubbed opener, not LaunchServices")
    }

    func testClickLaunchRequestsAnIconRefresh() async throws {
        let app = try makeBundle("Click")
        let appModel = AppModel()
        appModel.library.setApplications([app])
        defer { appModel.library.cleanupTimerAndObservers() }
        let requested = expectation(description: "launch icon refresh requested")
        appModel.library.iconRefreshObserver = { paths, source in
            if paths == [app.path], source == .launch { requested.fulfill() }
        }

        appModel.launchAndDismiss(app)

        await fulfillment(of: [requested], timeout: 5)
        XCTAssertEqual(openedURLs.map(\.path), [app.path])
        // Let the dismissal timer finish inside this test rather than after teardown.
        try await Task.sleep(nanoseconds: LaunchMetrics.dismissFeedbackNanoseconds + 100_000_000)
    }

    // MARK: - Bundle-change debounce

    func testBundleChangeBurstCoalescesIntoOneForcedRefresh() async throws {
        let first = try makeBundle("First")
        let second = try makeBundle("Second")
        library.setApplications([first, second])
        library.iconRefreshSettleNanoseconds = 50_000_000
        var runs: [Set<String>] = []
        let done = expectation(description: "refresh ran")
        library.iconRefreshObserver = { paths, source in
            guard source == .bundleChange else { return }
            runs.append(paths)
            done.fulfill()
        }

        // An updater rewriting many files: many events, two apps, inside one settle window.
        for _ in 0..<20 { library.scheduleIconRefresh(for: first.path) }
        library.scheduleIconRefresh(for: second.path)

        await fulfillment(of: [done], timeout: 5)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(runs, [[first.path, second.path]],
            "One refresh covering each affected app once, however many events arrived")
        XCTAssertNotNil(library.displayOrder.first(where: { $0.path == first.path })?.icon)
    }

    func testBundleChangeRefreshForcesRedecodeEvenWithFreshMtime() async throws {
        let app = try makeBundle("Forced")
        library.setApplications([app])
        library.iconRefreshSettleNanoseconds = 20_000_000
        let cached = IconCacheManager.shared.cacheIcon(
            solidIcon(.magenta), for: app.path, appearance: IconAppearance.current)
        library.setApplications([app]) // keep icon nil so the published result is observable
        let done = expectation(description: "refresh ran")
        library.iconRefreshObserver = { _, source in if source == .bundleChange { done.fulfill() } }

        library.scheduleIconRefresh(for: app.path)
        await fulfillment(of: [done], timeout: 5)
        try await Task.sleep(nanoseconds: 300_000_000)

        let published = try XCTUnwrap(library.displayOrder.first?.icon)
        XCTAssertFalse(published === cached,
            "The root mtime does not move when a nested .icns changes, so events must bypass the cache")
    }

    func testCleanupCancelsPendingBundleRefresh() async throws {
        let app = try makeBundle("Cancelled")
        library.setApplications([app])
        library.iconRefreshSettleNanoseconds = 100_000_000
        var ran = false
        library.iconRefreshObserver = { _, _ in ran = true }

        library.scheduleIconRefresh(for: app.path)
        library.cleanupTimerAndObservers()
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertFalse(ran, "Teardown must not leave a refresh scheduled")
    }

    func testBundleRefreshSkipsAppsThatNoLongerExist() async throws {
        let app = try makeBundle("Gone")
        library.setApplications([app])
        try FileManager.default.removeItem(atPath: app.path)

        await library.forceRefreshIcons(for: [app.path])

        XCTAssertNil(library.displayOrder.first?.icon,
            "A bundle deleted during the settle delay must not be replaced by a generic icon")
    }

    // MARK: - Which events may trigger a refresh (churn)

    func testOnlyIconRelevantBundlePathsAffectTheIcon() {
        let bundle = "/Applications/Foo.app"
        let relevant = [
            "/Applications/Foo.app/",
            "/Applications/Foo.app/Contents/",
            "/Applications/Foo.app/Contents/Info.plist",
            "/Applications/Foo.app/Contents/Resources/",
            "/Applications/Foo.app/Contents/Resources/AppIcon.icns",
            "/Applications/Foo.app/Contents/Resources/Assets.car",
        ]
        let churn = [
            "/Applications/Foo.app/Contents/MacOS/Foo",
            "/Applications/Foo.app/Contents/MacOS/",
            "/Applications/Foo.app/Contents/Frameworks/Sparkle.framework/",
            "/Applications/Foo.app/Contents/_CodeSignature/CodeResources",
            "/Applications/Foo.app/Contents/Resources/en.lproj/Localizable.strings",
            "/Applications/Foo.app/Contents/Resources/cache.db",
            "/Applications/Foo.app/Contents/Library/Caches/x",
        ]
        for path in relevant {
            XCTAssertTrue(DirectoryWatcher.affectsAppIcon(path, inBundle: bundle), path)
        }
        for path in churn {
            XCTAssertFalse(DirectoryWatcher.affectsAppIcon(path, inBundle: bundle), path)
        }
    }

    func testIconIrrelevantBundleWritesNeitherRefreshNorRescan() {
        var refreshed: [String] = []
        var rescans = 0
        let watcher = DirectoryWatcher(onChange: { rescans += 1 },
                                       onAppBundleChange: { refreshed.append($0) })

        watcher.handleEvents([
            "/Applications/Foo.app/Contents/MacOS/Foo",
            "/Applications/Foo.app/Contents/Library/Caches/x",
        ])

        XCTAssertTrue(refreshed.isEmpty, "Writes that cannot change an icon must not cost a re-decode")
        XCTAssertEqual(rescans, 0)
    }

    func testBundleRootEventRequestsBothIconRefreshAndRescan() {
        var refreshed: [String] = []
        var rescans = 0
        let watcher = DirectoryWatcher(onChange: { rescans += 1 },
                                       onAppBundleChange: { refreshed.append($0) })

        // An updater replacing the whole bundle reports the bundle itself.
        watcher.handleEvents(["/Applications/Foo.app/"])

        XCTAssertEqual(refreshed, ["/Applications/Foo.app"],
            "The icon refresh runs on its own short debounce, independent of the rescan")
        XCTAssertEqual(rescans, 1,
            "The rescan still runs: it refreshes version metadata and the recently-updated badge")
    }
}
