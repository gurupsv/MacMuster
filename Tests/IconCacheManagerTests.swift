import XCTest
import CryptoKit
@testable import MacMuster

final class IconCacheManagerTests: XCTestCase {

    // MARK: - Cache Key Generation (SHA256)

    // Appearance-keying of the cache lives in IconAppearanceTests.

    func testCacheKeyFullDigestNoTruncation() {
        let key1 = IconCacheManager.shared.cacheKey(for: "/Applications/Safari.app", appearance: .light)
        let key2 = IconCacheManager.shared.cacheKey(for: "/System/Applications/Calculator.app", appearance: .light)
        XCTAssertNotEqual(key1, key2, "Two apps in different top-level directories should have distinct cache keys")
    }

    func testSamePathProducesSameKey() {
        let path = "/Applications/Xcode.app"
        let key1 = IconCacheManager.shared.cacheKey(for: path, appearance: .light)
        let key2 = IconCacheManager.shared.cacheKey(for: path, appearance: .light)
        XCTAssertEqual(key1, key2, "Same path should produce the same cache key")
    }

    func testCacheKeyFullHexLength() {
        // SHA256 produces 32 bytes → 64 hex characters
        let key = IconCacheManager.shared.cacheKey(for: "/Applications/Safari.app", appearance: .light)
        XCTAssertEqual(key.count, 64, "SHA256 cache key should be 64 hex characters")
    }

    func testCacheKeyNoCollisionBetweenSharedPrefixPaths() {
        // Regression: the v2 cache key truncated the SHA256 to 8 bytes, so every app
        // under /System/Applications/* shared the same key. The v3 key uses the full
        // digest. Paths with long shared prefixes must produce different keys.
        let keyA = IconCacheManager.shared.cacheKey(for: "/System/Applications/Calculator.app", appearance: .light)
        let keyB = IconCacheManager.shared.cacheKey(for: "/System/Applications/Calendar.app", appearance: .light)
        let keyC = IconCacheManager.shared.cacheKey(for: "/System/Applications/Maps.app", appearance: .light)
        XCTAssertNotEqual(keyA, keyB, "Calculator and Calendar must have distinct cache keys")
        XCTAssertNotEqual(keyB, keyC, "Calendar and Maps must have distinct cache keys")
        XCTAssertNotEqual(keyA, keyC, "Calculator and Maps must have distinct cache keys")
    }

    func testCacheKeyForEmptyPath() {
        let key = IconCacheManager.shared.cacheKey(for: "", appearance: .light)
        XCTAssertEqual(key.count, 64, "Empty path should still produce a 64-char SHA256 key")
    }

    func testCacheKeyForPathWithSpecialCharacters() {
        let path = "/Applications/My App (Beta).app"
        let key = IconCacheManager.shared.cacheKey(for: path, appearance: .light)
        XCTAssertEqual(key.count, 64, "Path with spaces/parens should produce a valid 64-char key")
    }

    func testCacheKeyForLongPath() {
        let path = "/Users/test/Very/Long/Path/To/A/Nested/Directory/Containing/An/App.app"
        let key = IconCacheManager.shared.cacheKey(for: path, appearance: .light)
        XCTAssertEqual(key.count, 64, "Long path should still produce a 64-char key")
    }

    // MARK: - Mtime Cache

    func testCachedMtimeForNonExistentPathReturnsNil() {
        XCTAssertNil(IconCacheManager.shared.cachedMtime(for: "/NonExistent/Path.app"), "Non-existent path should return nil mtime")
    }

    func testCachedMtimeForRealAppReturnsNilWhenMtimeCacheEmpty() throws {
        // cachedMtime only returns entries already in mtimeCache. The mtimeCache is populated
        // by cacheIcon or pruneDeletedApps, not by cachedMtime itself. So by default it is nil.
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        XCTAssertNil(IconCacheManager.shared.cachedMtime(for: "/System/Applications/Calculator.app"),
            "Mtime cache is empty by default — cachedMtime returns nil")
    }

    func testMtimeCacheIsIdempotentAfterCacheIconPopulatesIt() throws {
        // cacheIcon populates the mtimeCache (via currentBundleModificationTime).
        // After cacheIcon, subsequent cachedMtime reads should return the same cached value.
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let icon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.green.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: "/System/Applications/Calculator.app", appearance: .light)
        let mtime1 = IconCacheManager.shared.cachedMtime(for: "/System/Applications/Calculator.app")
        let mtime2 = IconCacheManager.shared.cachedMtime(for: "/System/Applications/Calculator.app")
        let mtime3 = IconCacheManager.shared.cachedMtime(for: "/System/Applications/Calculator.app")
        XCTAssertNotNil(mtime1, "Mtime should be populated after cacheIcon")
        XCTAssertEqual(mtime1, mtime2, "First two mtime reads after cacheIcon should match")
        XCTAssertEqual(mtime2, mtime3, "Second and third mtime reads after cacheIcon should match")
    }

    // MARK: - Disk Cache Operations

    func testCachedAppPathsReportsWhatWasCached() throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        IconCacheManager.shared.clearAll()
        defer { IconCacheManager.shared.clearAll() }

        XCTAssertTrue(IconCacheManager.shared.cachedAppPaths(appearance: .light).isEmpty,
            "A cleared cache should report no entries")

        let icon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.gray.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: path, appearance: .light)

        XCTAssertEqual(IconCacheManager.shared.cachedAppPaths(appearance: .light).map(\.appPath), [path],
            "cachedAppPaths should report exactly the app that was cached")
    }

    func testCacheIconForNonExistentPathCachesNothing() {
        // Behaviour change (PERF-1): cacheIcon used to store in memory *before* reading the
        // mtime, so a path that could not be statted still produced a memory entry. Every cache
        // entry is now tagged with the mtime it was rendered for, and an untaggable entry can
        // never be validated on the way back out — so it is not stored at all. That also makes
        // this agree with testCachedIconForNonExistentPathReturnsNil below, which the old
        // behaviour contradicted (it passed only while nothing had populated that key).
        let icon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.blue.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: "/NonExistent/Path.app", appearance: .light)

        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: "/NonExistent/Path.app", appearance: .light),
            "An icon for a path with no readable mtime should not be cached — the entry could never be validated")
    }

    func testCachedIconForNonExistentPathReturnsNil() {
        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: "/NonExistent/Path.app", appearance: .light), "Non-existent path should return nil cached icon")
    }

    func testCacheIconForRealAppStoresInMemoryCache() throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let icon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: "/System/Applications/Calculator.app", appearance: .light)
        let cached = IconCacheManager.shared.cachedIcon(for: "/System/Applications/Calculator.app", appearance: .light)
        XCTAssertNotNil(cached, "Cached icon should be retrievable")
        XCTAssertEqual(cached?.size.width, icon.size.width, "Cached icon size should match")
        XCTAssertEqual(cached?.size.height, icon.size.height, "Cached icon height should match")
    }

    // MARK: - clearAll (force refresh)

    func testClearAllRemovesInMemoryCachedIcon() throws {
        // Uses a real on-disk path: cache entries are now tagged with the bundle's mtime, so a
        // path that cannot be statted is not cached at all (see
        // testCacheIconForNonExistentPathCachesNothing). A temp directory stands in for a bundle —
        // the cache only ever stats the path.
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClearAllTest-\(UUID().uuidString).app", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: path) }

        let icon = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.purple.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: path, appearance: .light)
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: path, appearance: .light), "Icon should be cached in memory before clearAll")

        IconCacheManager.shared.clearAll()

        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: path, appearance: .light), "clearAll should evict the in-memory cache")
    }

    /// `clearAll` moves the cache directory aside and deletes it in the background, so the main
    /// actor never waits on a recursive delete. The live cache must still be empty the moment it
    /// returns, and the moved-aside copy must not linger.
    func testClearAllEmptiesTheLiveCacheImmediatelyAndReclaimsTheDiscardedCopy() throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let icon = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.green.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: path, appearance: .light)
        XCTAssertFalse(IconCacheManager.shared.cachedAppPaths(appearance: .light).isEmpty,
            "Precondition: something is cached on disk")

        IconCacheManager.shared.clearAll()

        XCTAssertTrue(IconCacheManager.shared.cachedAppPaths(appearance: .light).isEmpty,
            "The live cache directory must be empty as soon as clearAll returns")
        let parent = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
            .appendingPathComponent("MacMuster", isDirectory: true)
        let deadline = Date().addingTimeInterval(5)
        func discardedCopies() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
                .filter { $0.hasPrefix("icons-v4-discarded-") }
        }
        while !discardedCopies().isEmpty && Date() < deadline { usleep(20_000) }
        XCTAssertTrue(discardedCopies().isEmpty, "The moved-aside cache should be deleted in the background")
    }

    func testClearAllRemovesDiskCacheForRealApp() throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let icon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.orange.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: path, appearance: .light)
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: path, appearance: .light), "Icon should be cached before clearAll")

        IconCacheManager.shared.clearAll()

        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: path, appearance: .light), "clearAll should evict both the memory and on-disk cache, forcing a fresh decode")
        XCTAssertTrue(IconCacheManager.shared.cachedAppPaths(appearance: .light).isEmpty, "clearAll should remove the on-disk cache directory entirely")
    }

    func testClearAllResetsMtimeCache() throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calculator.app") else {
            throw XCTSkip("Calculator.app not found on this machine")
        }
        let path = "/System/Applications/Calculator.app"
        let icon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
            NSColor.yellow.setFill()
            rect.fill()
            return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: path, appearance: .light)
        XCTAssertNotNil(IconCacheManager.shared.cachedMtime(for: path), "Mtime should be populated after cacheIcon")

        IconCacheManager.shared.clearAll()

        XCTAssertNil(IconCacheManager.shared.cachedMtime(for: path), "clearAll should reset the mtime cache")
    }

    // MARK: - newestCachedVariantMtime (per-app staleness input)

    /// A temp directory stands in for an app bundle — the cache only ever stats the path.
    private func makeTempBundlePath(label: String) throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewestVariant-\(label)-\(UUID().uuidString).app", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func makeSolidIcon(_ color: NSColor, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    func testNewestCachedVariantMtimeIsNilWhenNothingIsCached() throws {
        let path = try makeTempBundlePath(label: "empty")
        defer {
            IconCacheManager.shared.invalidateCachedIcons(for: path)
            try? FileManager.default.removeItem(atPath: path)
        }

        XCTAssertNil(IconCacheManager.shared.newestCachedVariantMtime(for: path),
            "A path with no cached variant has nothing to go stale — this reads as 'never refresh'")
    }

    func testNewestCachedVariantMtimeReturnsTheStampOfACachedVariant() throws {
        let path = try makeTempBundlePath(label: "single")
        defer {
            IconCacheManager.shared.invalidateCachedIcons(for: path)
            try? FileManager.default.removeItem(atPath: path)
        }
        // An explicit pre-raster mtime pins the stamp exactly instead of depending on when the
        // temp directory happened to be created.
        let renderedFor = Date(timeIntervalSince1970: 1_600_000_000)

        IconCacheManager.shared.cacheIcon(makeSolidIcon(.red, size: 32), for: path, appearance: .light, bundleMtime: renderedFor)

        XCTAssertEqual(IconCacheManager.shared.newestCachedVariantMtime(for: path)?.timeIntervalSince1970 ?? -1,
            renderedFor.timeIntervalSince1970, accuracy: 0.001,
            "The newest variant stamp must be the mtime the cached variant was rendered for")
    }

    func testNewestCachedVariantMtimeTakesTheNewestAcrossAppearances() throws {
        let path = try makeTempBundlePath(label: "both")
        defer {
            IconCacheManager.shared.invalidateCachedIcons(for: path)
            try? FileManager.default.removeItem(atPath: path)
        }
        // The realistic sequence behind the fix: the light variant was rendered for an old version
        // of the bundle, then a dark render landed after the update moved the mtime. Staleness must
        // compare against the *newest* stamp — picking the light one would re-render on every launch.
        let oldStamp = Date(timeIntervalSince1970: 1_600_000_000)
        let newStamp = oldStamp.addingTimeInterval(5000)

        IconCacheManager.shared.cacheIcon(makeSolidIcon(.red, size: 32), for: path, appearance: .light, bundleMtime: oldStamp)
        IconCacheManager.shared.cacheIcon(makeSolidIcon(.blue, size: 32), for: path, appearance: .dark, bundleMtime: newStamp)

        XCTAssertEqual(IconCacheManager.shared.newestCachedVariantMtime(for: path)?.timeIntervalSince1970 ?? -1,
            newStamp.timeIntervalSince1970, accuracy: 0.001,
            "With variants stamped at different mtimes the newest one must win")
    }

    func testNewestCachedVariantMtimeIgnoresOtherPaths() throws {
        let pathA = try makeTempBundlePath(label: "a")
        let pathB = try makeTempBundlePath(label: "b")
        defer {
            IconCacheManager.shared.invalidateCachedIcons(for: pathA)
            IconCacheManager.shared.invalidateCachedIcons(for: pathB)
            try? FileManager.default.removeItem(atPath: pathA)
            try? FileManager.default.removeItem(atPath: pathB)
        }
        let stampForA = Date(timeIntervalSince1970: 1_600_000_000)

        IconCacheManager.shared.cacheIcon(makeSolidIcon(.red, size: 32), for: pathA, appearance: .light, bundleMtime: stampForA)

        XCTAssertNil(IconCacheManager.shared.newestCachedVariantMtime(for: pathB),
            "Caching one app must not make another app look stale")
    }

    // MARK: - invalidateCachedIcons (per-app eviction on update)

    func testInvalidateCachedIconsRemovesMemoryAndDiskEntriesForThatPathOnly() throws {
        let pathA = try makeTempBundlePath(label: "invalidate-a")
        let pathB = try makeTempBundlePath(label: "invalidate-b")
        defer {
            IconCacheManager.shared.invalidateCachedIcons(for: pathA)
            IconCacheManager.shared.invalidateCachedIcons(for: pathB)
            try? FileManager.default.removeItem(atPath: pathA)
            try? FileManager.default.removeItem(atPath: pathB)
        }

        // cacheIcon with the default mtime stamps each entry and writes it to disk.
        IconCacheManager.shared.cacheIcon(makeSolidIcon(.red, size: 32), for: pathA, appearance: .light)
        IconCacheManager.shared.cacheIcon(makeSolidIcon(.blue, size: 32), for: pathB, appearance: .light)
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: pathA, appearance: .light), "Precondition: A is cached")
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: pathB, appearance: .light), "Precondition: B is cached")

        IconCacheManager.shared.invalidateCachedIcons(for: pathA)

        // Memory layer gone...
        XCTAssertNil(IconCacheManager.shared.newestCachedVariantMtime(for: pathA),
            "Invalidate must drop the memory variant stamp so staleness checks see nothing cached")
        XCTAssertNil(IconCacheManager.shared.cachedMtime(for: pathA),
            "Invalidate must drop the recorded mtime for the evicted path")
        // ...and disk gone too — a nil here would only prove the memory layer was cleared, since
        // `cachedIcon` falls back to re-decoding from disk.
        XCTAssertNil(IconCacheManager.shared.cachedAppPaths(appearance: .light).first(where: { $0.appPath == pathA }),
            "Invalidate must remove the on-disk entry for the evicted path, not just the memory one")
        // The other app is untouched — invalidation is per-path.
        XCTAssertNotNil(IconCacheManager.shared.cachedAppPaths(appearance: .light).first(where: { $0.appPath == pathB }),
            "Invalidating one app must leave every other app's entries in place")
    }

    func testInvalidateCachedIconsForUncachedPathIsANoOp() throws {
        let path = try makeTempBundlePath(label: "invalidate-noop")
        defer {
            IconCacheManager.shared.invalidateCachedIcons(for: path)
            try? FileManager.default.removeItem(atPath: path)
        }

        // Must not trap or throw; invalidating a path that was never cached is a normal case
        // (an app whose icon load failed, then got updated).
        IconCacheManager.shared.invalidateCachedIcons(for: path)

        XCTAssertNil(IconCacheManager.shared.newestCachedVariantMtime(for: path))
    }


    func testHexStringMatchesKnownSHA256Vector() {
        let digest = SHA256.hash(data: Data("abc".utf8))
        XCTAssertEqual(digest.hexString, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual([UInt8]([0x00, 0x0f, 0xa0, 0xff]).hexString, "000fa0ff")
    }
}