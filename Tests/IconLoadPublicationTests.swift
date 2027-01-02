import XCTest
@testable import MacMuster

/// Publication rules for the per-path load identity in `IconCacheManager`, the decode-count
/// contract between ordinary and forced loads, and the guards in `refreshIcon`.
///
/// Fixtures are temporary `.app` directories, so the real mtime-based staleness checks run.
@MainActor
final class IconLoadPublicationTests: XCTestCase {

    private var library: LibraryScanState!
    private var roots: [URL] = []

    override func setUp() async throws {
        clearAllUserDefaultsState()
        library = LibraryScanState()
        IconCacheManager.shared.clearAll()
    }

    override func tearDown() async throws {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        clearAllUserDefaultsState()
        IconCacheManager.shared.clearAll()
        library.cleanupTimerAndObservers()
        library = nil
    }

    // MARK: - Fixtures

    /// Creates a fresh temporary directory holding one minimal bundle per name, and returns their paths.
    private func makeBundles(_ names: [String]) throws -> [String] {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconLoadPublication-\(UUID().uuidString)", isDirectory: true)
        roots.append(root)
        return try names.map { name in
            let bundle = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(
                at: bundle.appendingPathComponent("Contents", isDirectory: true),
                withIntermediateDirectories: true
            )
            return bundle.path
        }
    }

    private func solidIcon(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    private func app(_ path: String, icon: NSImage?) -> Application {
        Application(id: path, name: (path as NSString).lastPathComponent, path: path, icon: icon,
                    installationDate: Date(), isFolder: false, containedApps: nil)
    }

    // MARK: - Publication rules

    // A superseded load publishes nothing and must not lift the forced-refresh marker that the
    // load replacing it relies on. Otherwise a variant the refresh purged could be served mid-refresh.
    func testSupersededLoadPublishesNothingAndDoesNotLiftTheForcedMarker() throws {
        let path = try makeBundles(["Superseded.app"])[0]
        let cache = IconCacheManager.shared
        let forcedID = cache.beginIconLoad(for: path, force: true)
        // Seed a variant the forced marker must hide. A plain store is used because it skips the
        // load-identity checks, so only the marker stands between this entry and a reader.
        _ = cache.cacheIcon(solidIcon(.red), for: path, appearance: .light, bundleMtime: nil)
        XCTAssertNil(cache.cachedIcon(for: path, appearance: .light),
                     "While a forced refresh is pending, reads of that path must be refused")

        let ordinaryID = cache.beginIconLoad(for: path, force: false)
        XCTAssertNil(cache.cacheIcon(solidIcon(.green), for: path, appearance: .light,
                                     bundleMtime: nil, loadID: forcedID),
                     "A superseded load must not publish")
        cache.finishIconLoad(forcedID, for: path)
        XCTAssertNil(cache.cachedIcon(for: path, appearance: .light),
                     "Finishing a superseded load must not lift the marker its replacement depends on")

        XCTAssertNotNil(cache.cacheIcon(solidIcon(.green), for: path, appearance: .light,
                                        bundleMtime: nil, loadID: ordinaryID),
                        "The current load must still publish")
        XCTAssertNotNil(cache.cachedIcon(for: path, appearance: .light),
                        "Publication by the current load lifts the marker and serves the new icon")
        cache.finishIconLoad(ordinaryID, for: path)
    }

    // A load cancelled before it reaches publication must hand nothing back to its caller.
    func testCancelledLoadReturnsNothingForPublication() async throws {
        let path = try makeBundles(["Cancelled.app"])[0]
        let cache = IconCacheManager.shared
        let loadID = cache.beginIconLoad(for: path, force: false)
        let icon = solidIcon(.red)

        // The task cannot start before this test suspends, so it observes the cancellation
        // deterministically at the publication check.
        let task = Task { () -> NSImage? in
            cache.cacheIcon(icon, for: path, appearance: .light, bundleMtime: nil, loadID: loadID)
        }
        task.cancel()

        let published = await task.value
        XCTAssertNil(published, "A cancelled load must not hand its icon back for publication")
        cache.finishIconLoad(loadID, for: path)
    }

    // The memory layer must refuse a load that is no longer current, even when a valid entry exists.
    func testCachedIconRefusesALoadThatIsNoLongerCurrent() throws {
        let path = try makeBundles(["Identity.app"])[0]
        let cache = IconCacheManager.shared
        _ = cache.cacheIcon(solidIcon(.blue), for: path, appearance: .light, bundleMtime: nil)

        let superseded = cache.beginIconLoad(for: path, force: false)
        let current = cache.beginIconLoad(for: path, force: false)

        XCTAssertNil(cache.cachedIcon(for: path, appearance: .light, loadID: superseded),
                     "A superseded load must not read the cache")
        XCTAssertNotNil(cache.cachedIcon(for: path, appearance: .light, loadID: current),
                        "The current load should read the valid entry")
        cache.finishIconLoad(superseded, for: path)
        cache.finishIconLoad(current, for: path)
    }

    // MARK: - Decode-count contract

    /// Counts decodes from the detached decode closure, which runs off the main actor.
    private final class DecodeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    // An ordinary load serves a valid cached icon and must not decode again.
    func testOrdinaryLoadServesValidCacheWithoutDecoding() async throws {
        let path = try makeBundles(["Cached.app"])[0]
        let seeded = IconCacheManager.shared.cacheIcon(
            solidIcon(.blue), for: path, appearance: IconAppearance.current, bundleMtime: nil
        )
        let decodes = DecodeCounter()

        let results = await IconService.shared.loadMissingIcons(for: [app(path, icon: nil)], force: false) { _, _, _ in
            decodes.increment()
            return NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                NSColor.green.setFill()
                rect.fill()
                return true
            }
        }

        XCTAssertEqual(decodes.count, 0, "A valid cache entry must satisfy an ordinary load without decoding")
        XCTAssertEqual(results.count, 1)
        XCTAssertTrue(results.first?.1 === seeded, "The ordinary load must return the cached icon itself")
    }

    // A forced load decodes even when a valid cache entry exists, and publishes the decoded icon.
    func testForcedLoadDecodesEvenWhenAValidCacheEntryExists() async throws {
        let path = try makeBundles(["Forced.app"])[0]
        let seeded = IconCacheManager.shared.cacheIcon(
            solidIcon(.blue), for: path, appearance: IconAppearance.current, bundleMtime: nil
        )
        let decodes = DecodeCounter()

        let results = await IconService.shared.loadMissingIcons(for: [app(path, icon: seeded)], force: true) { _, _, _ in
            decodes.increment()
            return NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
                NSColor.green.setFill()
                rect.fill()
                return true
            }
        }

        XCTAssertEqual(decodes.count, 1, "A forced load must decode exactly once")
        XCTAssertEqual(results.count, 1)
        XCTAssertFalse(results.first?.1 === seeded, "A forced load must not hand back the cached icon")
    }

    // MARK: - refreshIcon guards

    // A bundle removed since the catalog was built must not reach the loader, and its tile must stay as it was.
    func testRefreshIconSkipsTheLoaderWhenTheBundleWasRemoved() async throws {
        let path = try makeBundles(["Removed.app"])[0]
        try FileManager.default.removeItem(atPath: path)
        let original = solidIcon(.red)
        let tracked = app(path, icon: original)
        library.appPathIndex = [path: tracked]
        library.displayOrder = [tracked]
        let slot = library.iconSlot(for: path)
        slot.icon = original

        var loaderCalls = 0
        await library.refreshIcon(for: path, loadIcons: { _ in
            loaderCalls += 1
            return []
        })

        XCTAssertEqual(loaderCalls, 0, "A removed bundle must not be decoded")
        XCTAssertTrue(library.appPathIndex[path]?.icon === original)
        XCTAssertTrue(slot.icon === original)
    }

    // A loader that returns nothing (a failed decode) must leave the existing tile in place.
    func testRefreshIconKeepsTheExistingTileWhenTheLoaderReturnsNothing() async throws {
        let path = try makeBundles(["Failed.app"])[0]
        let original = solidIcon(.red)
        let tracked = app(path, icon: original)
        library.appPathIndex = [path: tracked]
        library.displayOrder = [tracked]
        let slot = library.iconSlot(for: path)
        slot.icon = original

        await library.refreshIcon(for: path, loadIcons: { _ in [] })

        XCTAssertTrue(library.appPathIndex[path]?.icon === original, "A failed refresh must keep the index's icon")
        XCTAssertTrue(slot.icon === original, "A failed refresh must keep the tile's icon")
    }
}
