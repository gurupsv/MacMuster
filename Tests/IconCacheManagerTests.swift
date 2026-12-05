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


    // MARK: - cachedEntryBundleMtime (render-time mtime read from the .meta entry)

    private func makeTempBundleDir() throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetaRead-\(UUID().uuidString).app", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func makeSolidIcon(_ color: NSColor) -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    func testCachedEntryBundleMtimeReturnsNilWhenNoEntryExists() {
        // A path that was never cached has no `.meta` file — the helper must report nil rather
        // than fabricate a value, so callers can distinguish "nothing cached" from "stale".
        let path = "/NonExistent/MetaRead-\(UUID().uuidString).app"
        XCTAssertNil(IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .light),
            "No cache entry should read as nil render-time mtime")
    }

    func testCachedEntryBundleMtimeReturnsTheRenderTimeMtimeRecordedByCacheIcon() throws {
        let path = try makeTempBundleDir()
        defer { try? FileManager.default.removeItem(atPath: path) }

        IconCacheManager.shared.cacheIcon(makeSolidIcon(.gray), for: path, appearance: .light)

        let recorded = try XCTUnwrap(
            IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .light),
            "After cacheIcon the .meta entry must carry a readable bundleMtime")
        // cacheIcon stamps the entry with the mtime it statted at write time; 1 s of slack covers
        // the sub-second truncation between the two reads.
        let stat = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
        XCTAssertEqual(recorded.timeIntervalSince1970, stat.timeIntervalSince1970, accuracy: 1.0,
            "The recorded render-time mtime must match the bundle's mtime at cache time")
    }

    func testCachedEntryBundleMtimeKeepsRenderTimeValueAfterTheBundleChanges() throws {
        // Pins the property `refreshIconsIfStale` depends on: this helper reports the mtime the
        // icon was RENDERED for, not the bundle's current one. The old staleness check compared a
        // fresh stat against `mtimeCache`, which `currentBundleModificationTime` had just written
        // through — comparing a number with itself and never finding anything stale. Reading the
        // `.meta` value must keep returning the pre-update mtime after the bundle moves on.
        let path = try makeTempBundleDir()
        defer { try? FileManager.default.removeItem(atPath: path) }

        IconCacheManager.shared.cacheIcon(makeSolidIcon(.gray), for: path, appearance: .light)
        let renderedFor = try XCTUnwrap(
            IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .light))

        // The "update": move the bundle 1 hour into the future.
        try FileManager.default.setAttributes(
            [.modificationDate: renderedFor.addingTimeInterval(3600)], ofItemAtPath: path)

        let reread = try XCTUnwrap(IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .light))
        XCTAssertEqual(reread.timeIntervalSince1970, renderedFor.timeIntervalSince1970, accuracy: 0.001,
            "The helper must keep reporting the render-time mtime, not the bundle's new one")

        // Unlike `cachedIcon`'s staleness path, reading never deletes: a second read still finds
        // the entry (deciding is the caller's job).
        XCTAssertNotNil(IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .light),
            "Reading the render-time mtime must not delete the cache entry")
    }

    func testCachedEntryBundleMtimeIsScopedPerAppearance() throws {
        // Light and dark variants are separate `.meta` entries; asking for an appearance that was
        // never cached must read as nil, not borrow the other variant's value.
        let path = try makeTempBundleDir()
        defer { try? FileManager.default.removeItem(atPath: path) }

        IconCacheManager.shared.cacheIcon(makeSolidIcon(.gray), for: path, appearance: .light)

        XCTAssertNotNil(IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .light),
            "The cached light entry must be readable")
        XCTAssertNil(IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .dark),
            "An uncached dark variant must read as nil, not the light entry's value")

        IconCacheManager.shared.cacheIcon(makeSolidIcon(.black), for: path, appearance: .dark)
        XCTAssertNotNil(IconCacheManager.shared.cachedEntryBundleMtime(for: path, appearance: .dark),
            "After caching dark too, both variants must be readable independently")
    }

    func testHexStringMatchesKnownSHA256Vector() {
        let digest = SHA256.hash(data: Data("abc".utf8))
        XCTAssertEqual(digest.hexString, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual([UInt8]([0x00, 0x0f, 0xa0, 0xff]).hexString, "000fa0ff")
    }
}