import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import MacMuster

/// A real PNG of the given size, encoded the way `IconCacheManager` encodes its bitmaps.
func makeTestPNG(width: Int = 4, height: Int = 4) -> Data {
    let data = NSMutableData()
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
    else { return Data() }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// Covers the restore hardening for two audit findings:
///
/// - **M1** — a restored icon pack reached ImageIO as arbitrary bytes in any format ImageIO sniffs.
///   Bitmaps must now be plausibly sized PNGs both when restored and when read from the cache.
/// - **M2** — a restore applied without a preview whenever no app was missing, with no copy of
///   the setup it replaced. The preview now lists what changes, and a snapshot is written first.
@MainActor
final class RestoreHardeningTests: XCTestCase {

    private var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacMuster/icons-v4", isDirectory: true)
    }

    private func key(_ seed: String) -> String {
        String(repeating: seed, count: 64 / seed.count)
    }

    private func tiffData() -> Data {
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        return image.tiffRepresentation ?? Data()
    }

    /// A real PNG whose IHDR claims `width` × `height`.
    private func pngClaiming(width: UInt32, height: UInt32) -> Data {
        var bytes = [UInt8](makeTestPNG())
        for (offset, value) in [(16, width), (20, height)] {
            bytes[offset] = UInt8(value >> 24 & 0xFF)
            bytes[offset + 1] = UInt8(value >> 16 & 0xFF)
            bytes[offset + 2] = UInt8(value >> 8 & 0xFF)
            bytes[offset + 3] = UInt8(value & 0xFF)
        }
        return Data(bytes)
    }

    private func makeArchive(
        icons: [String: Data] = [:],
        customDirectories: [String] = [],
        hotCornerEnabled: Bool? = nil,
        hotCorner: String? = nil,
        appFolders: [AppFolder] = [],
        customOrder: [String: Int] = [:],
        currentFolderId: String? = nil
    ) -> BackupManager.BackupArchive {
        BackupManager.BackupArchive(
            appFolders: appFolders,
            customOrder: customOrder,
            hiddenAppPaths: [],
            sortOption: ApplicationSorter.SortOption.name.rawValue,
            iconSize: IconSize.medium.rawValue,
            showFoldersFirst: false,
            refreshInterval: 300,
            currentFolderId: currentFolderId,
            customDirectories: customDirectories,
            glowEnabled: false,
            glowColor: "#ffffff",
            glowIntensity: 0.5,
            glowWidth: 10,
            fontFamily: "System",
            fontSize: 14,
            fontWeight: "Regular",
            pressFeedbackEnabled: true,
            recentAppsEnabled: false,
            overlayOpacity: GlowMetrics.overlayOpacityDefault,
            showInDock: true,
            hotCornerEnabled: hotCornerEnabled,
            hotCorner: hotCorner,
            icons: BackupManager.IconPack(entries: icons)
        )
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RestoreHardening-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - M1: PNG shape check

    func testPlausiblePNGAcceptsARealCacheSizedPNG() {
        let size = IconMetrics.iconRasterPixelSizePx
        XCTAssertTrue(IconCacheManager.isPlausibleCachePNG(makeTestPNG(width: size, height: size)))
    }

    func testPlausiblePNGRejectsOtherFormatsAndGarbage() {
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(tiffData()), "TIFF must not reach ImageIO from a restore")
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(Data()))
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(Data([0xAB, 0xCD])))
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(makeTestPNG().prefix(20)), "A truncated header is not a PNG")
        var wrongChunk = [UInt8](makeTestPNG())
        wrongChunk[12] = UInt8(ascii: "X")
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(Data(wrongChunk)), "IHDR must be the first chunk")
    }

    func testPlausiblePNGBoundsTheClaimedDimensions() {
        let max = UInt32(ImportLimits.maxIconPixelSize)
        XCTAssertTrue(IconCacheManager.isPlausibleCachePNG(pngClaiming(width: max, height: max)))
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(pngClaiming(width: max + 1, height: 4)))
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(pngClaiming(width: 4, height: 100_000)))
        XCTAssertFalse(IconCacheManager.isPlausibleCachePNG(pngClaiming(width: 0, height: 4)))
    }

    func testIconPackEntryCheckCoversBitmapsAndSidecars() {
        let bitmap = key("1a2b")
        XCTAssertTrue(BackupManager.isRestorableIconPackEntry(key: bitmap, data: makeTestPNG()))
        XCTAssertFalse(BackupManager.isRestorableIconPackEntry(key: bitmap, data: tiffData()))
        XCTAssertFalse(BackupManager.isRestorableIconPackEntry(key: "../evil", data: makeTestPNG()))

        let sidecar = bitmap + BackupManager.iconMetaSuffix
        XCTAssertTrue(BackupManager.isRestorableIconPackEntry(key: sidecar, data: Data("{}".utf8)))
        XCTAssertFalse(BackupManager.isRestorableIconPackEntry(key: sidecar, data: Data()))
        XCTAssertFalse(BackupManager.isRestorableIconPackEntry(
            key: sidecar, data: Data(count: ImportLimits.maxIconMetaBytes + 1)))
    }

    func testRestoreSkipsNonPNGBitmapsButWritesValidOnes() async {
        let tiffKey = key("dead")
        let pngKey = key("beef")
        defer {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(tiffKey))
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(pngKey))
        }
        let png = makeTestPNG()
        let archive = makeArchive(icons: [tiffKey: tiffData(), pngKey: png])

        await BackupManager.shared.apply(
            preview: BackupManager.BackupPreview(archive: archive, validAppPaths: [], missingAppPaths: []))

        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent(tiffKey).path),
            "A non-PNG bitmap from a backup must not be written into the cache")
        XCTAssertEqual(try? Data(contentsOf: cacheDir.appendingPathComponent(pngKey)), png,
            "A valid PNG alongside it should still be restored")
    }

    func testCachedIconRefusesANonPNGFileAlreadyInTheCache() throws {
        let bundlePath = try makeTempDirectory().appendingPathComponent("Fake.app", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: bundlePath, withIntermediateDirectories: true)
        defer { IconCacheManager.shared.pruneDeletedApps(currentAppPaths: []) }

        let icon = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { rect in
            NSColor.blue.setFill(); rect.fill(); return true
        }
        IconCacheManager.shared.cacheIcon(icon, for: bundlePath, appearance: .light)
        let bitmapURL = cacheDir.appendingPathComponent(
            IconCacheManager.shared.cacheKey(for: bundlePath, appearance: .light))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bitmapURL.path), "Precondition: the icon was cached")

        // Swap the bitmap for another format, as a restored or planted file could, and drop the
        // memory layer so the read goes to disk.
        try tiffData().write(to: bitmapURL)
        IconCacheManager.shared.evictMemoryVariants(for: [bundlePath], appearance: .light)

        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "A cache file that is not a PNG must not be decoded")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bitmapURL.path), "The bad entry should be dropped")
    }

    // MARK: - M2: snapshot

    func testSnapshotIsARestorableBackupFile() throws {
        let directory = try makeTempDirectory()
        let archive = makeArchive(customDirectories: ["/Applications/Tools"])

        let url = try XCTUnwrap(BackupManager.writeSnapshot(archive, in: directory, at: Date(), keeping: 5))

        XCTAssertTrue(url.lastPathComponent.hasPrefix(BackupManager.preRestoreSnapshotPrefix))
        let decoded = try XCTUnwrap(BackupManager.decodeArchive(from: Data(contentsOf: url)),
            "A snapshot must pass the same integrity check as any backup, so it can be restored")
        XCTAssertEqual(decoded.customDirectories, ["/Applications/Tools"])
    }

    func testSnapshotsArePrunedToTheNewest() throws {
        let directory = try makeTempDirectory()
        let unrelated = directory.appendingPathComponent("keep-me.json")
        try Data("{}".utf8).write(to: unrelated)

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let urls = (0..<4).compactMap {
            BackupManager.writeSnapshot(makeArchive(), in: directory, at: start.addingTimeInterval(Double($0) * 60), keeping: 2)
        }
        XCTAssertEqual(urls.count, 4)

        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(BackupManager.preRestoreSnapshotPrefix) }
        XCTAssertEqual(Set(remaining), Set(urls.suffix(2).map(\.lastPathComponent)), "Only the two newest snapshots stay")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "Pruning touches only snapshot files")
    }

    func testSnapshotFailsWhenTheDirectoryCannotBeCreated() throws {
        let file = try makeTempDirectory().appendingPathComponent("not-a-directory")
        try Data().write(to: file)
        XCTAssertNil(BackupManager.writeSnapshot(makeArchive(), in: file, at: Date(), keeping: 5),
            "A failed snapshot must report failure, which is what stops the restore")
    }

    // MARK: - M2: disclosure

    func testRestoreChangesAlwaysNameFoldersHiddenAppsAndSettings() {
        let changes = BackupManager.restoreChanges(
            for: makeArchive(), currentCustomDirectories: [])
        XCTAssertEqual(changes, [.folders, .hiddenApps, .settings])
    }

    func testRestoreChangesNameIconsOnlyWhenThePackHasEntries() {
        let changes = BackupManager.restoreChanges(
            for: makeArchive(icons: [key("cafe"): makeTestPNG()]), currentCustomDirectories: [])
        XCTAssertTrue(changes.contains(.icons))
    }


    func testRestoreChangesListOnlyValidNewScanFolders() throws {
        let existing = try makeTempDirectory().path
        let added = try makeTempDirectory().path
        let archive = makeArchive(customDirectories: [existing, added, "/", "relative/path"])

        let changes = BackupManager.restoreChanges(
            for: archive, currentCustomDirectories: [existing])

        XCTAssertTrue(changes.contains(.addsScanFolders([added])),
            "Only folders the restore would really add are listed; invalid ones are dropped on apply anyway")
    }

    func testPreviewPanelKeepsTheChangesItIsGiven() {
        let panel = RestorePreviewPanel(folderCount: 1, appCount: 2, missingCount: 0, missingPaths: [],
                                        changes: [.folders, .settings])
        XCTAssertEqual(panel.changes, [.folders, .settings])
    }

    // MARK: - L6: a restore never turns the hot corner on

    private func applyArchive(_ archive: BackupManager.BackupArchive) async {
        await BackupManager.shared.apply(
            preview: BackupManager.BackupPreview(archive: archive, validAppPaths: [], missingAppPaths: []))
    }

    private func resetHotCorner() {
        for key in ["hotCornerEnabled", "hotCorner"] { UserDefaults.standard.removeObject(forKey: key) }
        addTeardownBlock { @MainActor in
            for key in ["hotCornerEnabled", "hotCorner"] { UserDefaults.standard.removeObject(forKey: key) }
        }
    }

    func testRestoreDoesNotTurnTheHotCornerOn() async {
        resetHotCorner()
        await applyArchive(makeArchive(hotCornerEnabled: true, hotCorner: HotCorner.topLeft.rawValue))
        XCTAssertFalse(PreferencesStore.shared.loadHotCornerEnabled(),
            "A file must not switch on a global pointer monitor the user did not")
        XCTAssertEqual(PreferencesStore.shared.loadHotCorner(), HotCorner.topLeft.rawValue,
            "While off, the archived position is kept, inert until the user enables it")
    }

    func testRestoreLeavesALiveHotCornerWhereTheUserPutIt() async {
        resetHotCorner()
        PreferencesStore.shared.saveHotCornerEnabled(true)
        PreferencesStore.shared.saveHotCorner(HotCorner.bottomRight.rawValue)
        await applyArchive(makeArchive(hotCornerEnabled: true, hotCorner: HotCorner.topLeft.rawValue))
        XCTAssertTrue(PreferencesStore.shared.loadHotCornerEnabled())
        XCTAssertEqual(PreferencesStore.shared.loadHotCorner(), HotCorner.bottomRight.rawValue)
    }

    func testRestoreMayTurnTheHotCornerOff() async {
        resetHotCorner()
        PreferencesStore.shared.saveHotCornerEnabled(true)
        await applyArchive(makeArchive(hotCornerEnabled: false))
        XCTAssertFalse(PreferencesStore.shared.loadHotCornerEnabled())
    }

    // MARK: - L7: the preview lists a bounded number of paths

    func testPreviewListsAtMostTheCapAndCountsTheRest() {
        let paths = (0..<50_000).map { "/Applications/App\($0).app" }
        let listing = RestorePreviewView.listing(of: paths)
        XCTAssertEqual(listing.shown.count, BackupMetrics.maxListedMissingPaths)
        XCTAssertEqual(listing.shown.first, "/Applications/App0.app")
        XCTAssertEqual(listing.remaining, 50_000 - BackupMetrics.maxListedMissingPaths)
    }

    func testPreviewListsShortListsWhole() {
        let listing = RestorePreviewView.listing(of: ["/a.app", "/a.app"])
        XCTAssertEqual(listing.shown, ["/a.app", "/a.app"], "Duplicates must not break the list")
        XCTAssertEqual(listing.remaining, 0)
    }

    func testLaunchieImportCountsAnAppMissingFromSeveralFoldersOnce() throws {
        let json = #"""
        {"folders": {"folders": [
            {"id": "6F1A2B3C-0000-4000-8000-0000000000A1", "name": "One", "apps": ["/Applications/Gone-L7.app"]},
            {"id": "6F1A2B3C-0000-4000-8000-0000000000A2", "name": "Two", "apps": ["/Applications/Gone-L7.app"]}
        ]}, "layout": {"positions": {}}}
        """#
        let url = try makeTempDirectory().appendingPathComponent("launchie.json")
        try Data(json.utf8).write(to: url)
        let preview = try XCTUnwrap(LaunchieImporter.shared.parse(from: url))
        XCTAssertEqual(preview.missingPaths, ["/Applications/Gone-L7.app"])
        XCTAssertEqual(preview.missingCount, 1)
    }

    // MARK: - L8: re-keyed folders keep their position

    func testReKeyedFolderKeepsItsGridSlotAndOpenState() throws {
        let valid = AppFolder(id: "6F1A2B3C-0000-4000-8000-0000000000B1", name: "Valid", appPaths: [])
        let malformed = AppFolder(id: "not-a-uuid", name: "Malformed", appPaths: [])
        let archive = makeArchive(
            appFolders: [valid, malformed],
            customOrder: [valid.id: 0, "not-a-uuid": 3, "/Applications/Safari.app": 7],
            currentFolderId: "not-a-uuid")

        let restored = BackupManager.restoredFolders(archive, validAppPaths: [])

        let newId = try XCTUnwrap(restored.folders.first { $0.name == "Malformed" }?.id)
        XCTAssertNotEqual(newId, "not-a-uuid", "Precondition: the sanitizer re-keyed it")
        XCTAssertEqual(restored.customOrder[newId], 3, "The re-keyed folder keeps its grid slot")
        XCTAssertNil(restored.customOrder["not-a-uuid"], "The stale id must not linger in the order")
        XCTAssertEqual(restored.customOrder[valid.id], 0)
        XCTAssertEqual(restored.customOrder["/Applications/Safari.app"], 7, "App slots are untouched")
        XCTAssertEqual(restored.currentFolderId, newId, "The open folder follows the re-key")
    }

    func testFolderIdShapedLikeAnAppPathDoesNotMoveThatApp() {
        let hostile = AppFolder(id: "/Applications/Safari.app", name: "Hostile", appPaths: [])
        let archive = makeArchive(appFolders: [hostile], customOrder: ["/Applications/Safari.app": 5])
        let restored = BackupManager.restoredFolders(archive, validAppPaths: [])
        XCTAssertEqual(restored.customOrder, ["/Applications/Safari.app": 5])
    }

    func testRestoredFoldersDropMissingAppsAndKeepTimestamps() {
        let edited = Date(timeIntervalSince1970: 1_700_000_000)
        var folder = AppFolder(id: "6F1A2B3C-0000-4000-8000-0000000000C1", name: "Tools",
                               appPaths: ["/Applications/Here.app", "/Applications/Gone.app"])
        folder.modifiedAt = edited
        let restored = BackupManager.restoredFolders(
            makeArchive(appFolders: [folder]), validAppPaths: ["/Applications/Here.app"])
        XCTAssertEqual(restored.folders.first?.appPaths, ["/Applications/Here.app"])
        XCTAssertEqual(restored.folders.first?.modifiedAt, edited, "Dropping a missing app is not a user edit")
        XCTAssertEqual(restored.folders.first?.createdAt, folder.createdAt)
    }
}
