import XCTest
@testable import MacMuster

/// Covers "an app changed its icon and MacMuster kept showing the old one" at the level the user
/// sees it: the image in the cell's `IconSlot`, compared by colour rather than by a flag.
///
/// Rewriting a file inside a bundle leaves the `.app` folder's mtime alone, and the system's icon
/// cache is keyed on that mtime. `systemIcon` stands in for that cache: a decode that keeps
/// answering with the old artwork. Stubbing it makes the defect deterministic, and keeps temporary
/// bundles away from `NSWorkspace`, which registers every `.app` it is asked about.
@MainActor
final class IconRefreshTests: XCTestCase {

    private var library: LibraryScanState!
    private var root: String!
    private var systemDecodes: Counter!

    private let darkIcon = "/System/Applications/Calculator.app/Contents/Resources/AppIcon.icns"
    private let blueIcon = "/System/Applications/Preview.app/Contents/Resources/AppIcon.icns"

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func increment() { lock.withLock { value += 1 } }
    }

    override func setUp() async throws {
        for source in [darkIcon, blueIcon] where !FileManager.default.fileExists(atPath: source) {
            throw XCTSkip("\(source) not found on this machine")
        }
        clearAllUserDefaultsState()
        IconCacheManager.shared.clearAll()
        systemDecodes = Counter()
        library = LibraryScanState()
        library.iconRefreshScheduler = { _ in }
        library.iconLoader = { [systemDecodes] apps in
            await Self.load(apps, force: true, counting: systemDecodes!)
        }
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconRefreshTests-\(UUID().uuidString)", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        library?.cleanupTimerAndObservers()
        library = nil
        if let root { try? FileManager.default.removeItem(atPath: root) }
        IconCacheManager.shared.clearAll()
        clearAllUserDefaultsState()
    }

    // MARK: - Helpers

    /// The production load, with the system's stale answer (solid red) in place of `NSWorkspace`.
    private static func load(_ apps: [Application], force: Bool, counting counter: Counter) async -> [(String, NSImage)] {
        await IconService.shared.loadMissingIcons(for: apps, force: force) { _, _, _ in
            counter.increment()
            return systemIcon()
        }
    }

    nonisolated private static func systemIcon() -> NSImage {
        NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
    }

    private func makeApp(_ relativePath: String, icon: String, catalog: String? = nil) throws -> Application {
        let path = root + "/" + relativePath
        try FileManager.default.createDirectory(atPath: path + "/Contents/Resources", withIntermediateDirectories: true)
        try writePlist(in: path, catalogIcon: catalog != nil)
        try FileManager.default.copyItem(atPath: icon, toPath: path + "/Contents/Resources/Icon.icns")
        if let catalog { try Data(catalog.utf8).write(to: URL(fileURLWithPath: path + "/Contents/Resources/Assets.car")) }
        // The cell and the cache both start out holding what the system drew for this version.
        let drawn = IconCacheManager.shared.cacheIcon(Self.systemIcon(), for: path, appearance: IconAppearance.current)
        return Application(id: path, name: relativePath, path: path, icon: drawn,
                           installationDate: Date(), isFolder: false, containedApps: nil)
    }

    private func writePlist(in path: String, catalogIcon: Bool, version: Int = 1) throws {
        var plist: [String: Any] = ["CFBundlePackageType": "APPL", "CFBundleIconFile": "Icon", "CFBundleVersion": "\(version)"]
        if catalogIcon { plist["CFBundleIconName"] = "AppIcon" }
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
    }

    /// Swaps the icon file and checks the premise: the `.app` folder's own mtime must not move.
    private func replaceIcon(of app: Application, with source: String) throws {
        let before = IconCacheManager.shared.currentBundleModificationTime(for: app.path)
        let destination = app.path + "/Contents/Resources/Icon.icns"
        try FileManager.default.removeItem(atPath: destination)
        try FileManager.default.copyItem(atPath: source, toPath: destination)
        XCTAssertEqual(before, IconCacheManager.shared.currentBundleModificationTime(for: app.path))
    }

    private func meanColor(_ image: NSImage?) throws -> [Double] {
        let cgImage = try XCTUnwrap(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let side = 16
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<3).map { channel in
            (0..<(side * side)).reduce(0.0) { $0 + Double(data[$1 * 4 + channel]) } / Double(side * side)
        }
    }

    private func distance(_ image: NSImage?, _ iconFile: String) throws -> Double {
        let other = try meanColor(NSImage(contentsOfFile: iconFile))
        return zip(try meanColor(image), other).reduce(0) { $0 + abs($1.0 - $1.1) }
    }

    private func assertShows(_ iconFile: String, _ app: Application, _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertLessThan(try distance(library.iconSlot(for: app.path).icon, iconFile), 20, message, file: file, line: line)
    }

    private func status(_ app: Application) -> IconCacheManager.CachedIconStatus {
        IconCacheManager.shared.cachedIconStatus(for: app.path, appearance: IconAppearance.current)
    }

    // MARK: - An icon rewritten inside an unchanged bundle

    func testTheTwoIconsUsedHereCanBeToldApart() throws {
        XCTAssertGreaterThan(try distance(NSImage(contentsOfFile: darkIcon), blueIcon), 25)
    }

    func testABundleEventShowsTheRewrittenIconNotTheSystemsOldOne() async throws {
        let app = try makeApp("Event.app", icon: darkIcon)
        library.setApplications([app])
        try replaceIcon(of: app, with: blueIcon)

        await library.scheduleIconRefresh(for: app.path)?.value
        try assertShows(blueIcon, app, "The cell must show the artwork now in the bundle")

        // A second rewrite, with nothing relaunched in between.
        try replaceIcon(of: app, with: darkIcon)
        await library.scheduleIconRefresh(for: app.path)?.value
        try assertShows(darkIcon, app, "The entry the first refresh wrote must not hide the second one")
        XCTAssertEqual(systemDecodes.count, 0, "The system's icon cache still holds the old artwork")
    }

    func testALaunchNoticesARewrittenIcon() async throws {
        let app = try makeApp("Launch.app", icon: darkIcon)
        library.setApplications([app])
        try replaceIcon(of: app, with: blueIcon)

        await library.refreshIconIfStaleTask(for: app.path).value

        try assertShows(blueIcon, app, "A launch must compare the artwork, not only the bundle's mtime")
    }

    func testTheSweepNoticesARewrittenIcon() async throws {
        let app = try makeApp("Swept.app", icon: darkIcon)
        library.setApplications([app])
        try replaceIcon(of: app, with: blueIcon)

        await library.refreshCachedIcons()

        try assertShows(blueIcon, app, "The sweep is the backstop for a change no event reported")
    }

    /// "Refresh Now" wipes the cache and re-decodes every app, which used to draw the system's old
    /// artwork and record it as current.
    func testRefreshNowDoesNotBringTheOldIconBack() async throws {
        let app = try makeApp("RefreshNow.app", icon: darkIcon)
        library.setApplications([app])
        try replaceIcon(of: app, with: blueIcon)
        await library.scheduleIconRefresh(for: app.path)?.value

        IconCacheManager.shared.clearAll()
        var reset = app
        reset.icon = nil
        let reloaded = await Self.load([reset], force: false, counting: systemDecodes)

        XCTAssertLessThan(try distance(reloaded.first?.1, blueIcon), 20)
        XCTAssertEqual(status(app), .current)
    }

    func testAMovedBundleMtimeHandsTheIconBackToTheSystem() async throws {
        let app = try makeApp("Replaced.app", icon: darkIcon)
        library.setApplications([app])
        try replaceIcon(of: app, with: blueIcon)
        await library.scheduleIconRefresh(for: app.path)?.value
        XCTAssertEqual(systemDecodes.count, 0)

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: app.path)
        await library.scheduleIconRefresh(for: app.path)?.value

        XCTAssertEqual(systemDecodes.count, 1, "The system re-reads a bundle whose mtime moved, and frames it as Finder does")
        XCTAssertEqual(status(app), .current)
    }

    // MARK: - Asset-catalog icons

    /// Most apps ship both, and their `.icns` often looks different from the catalog icon Finder shows.
    func testACatalogEditNeverFallsBackToTheIcnsAndIsNotRecordedAsCurrent() async throws {
        let app = try makeApp("Catalog.app", icon: blueIcon, catalog: "v1")
        library.setApplications([app])
        try Data("v2-longer".utf8).write(to: URL(fileURLWithPath: app.path + "/Contents/Resources/Assets.car"))

        await library.scheduleIconRefresh(for: app.path)?.value

        XCTAssertEqual(systemDecodes.count, 1, "The system's rendering is the only faithful one")
        XCTAssertGreaterThan(try distance(library.iconSlot(for: app.path).icon, blueIcon), 60)
        XCTAssertEqual(status(app), .uncached, "Possibly outdated artwork must not be recorded as current")

        await library.refreshIconIfStaleTask(for: app.path).value
        XCTAssertEqual(systemDecodes.count, 2, "An unverified icon is retried rather than skipped as uncached")
        XCTAssertTrue(IconCacheManager.shared.hasInPlaceEdit(for: app.path), "The sweep has to retry it too")

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: app.path)
        await library.refreshIconIfStaleTask(for: app.path).value
        XCTAssertEqual(status(app), .current, "Once the bundle's mtime moves the system's answer can be trusted again")
    }

    // MARK: - What must not cost a decode

    func testUnrelatedWritesInsideTheBundleDecodeNothing() async throws {
        let app = try makeApp("Busy.app", icon: darkIcon)
        library.setApplications([app])
        let shown = library.iconSlot(for: app.path).icon
        try Data("state".utf8).write(to: URL(fileURLWithPath: app.path + "/Contents/Resources/state.json"))
        try writePlist(in: app.path, catalogIcon: false, version: 2)

        await library.scheduleIconRefresh(for: app.path)?.value

        XCTAssertEqual(systemDecodes.count, 0)
        XCTAssertTrue(library.iconSlot(for: app.path).icon === shown)
    }

    // MARK: - Nested apps

    func testAnEventForTheOuterBundleReachesTheAppsInsideIt() async throws {
        let outer = try makeApp("Outer.app", icon: darkIcon)
        let inner = try makeApp("Outer.app/Contents/Applications/Inner.app", icon: darkIcon)
        let neighbour = try makeApp("Outer.app.app", icon: darkIcon)
        library.setApplications([outer, inner, neighbour])
        let neighbourIcon = library.iconSlot(for: neighbour.path).icon
        try replaceIcon(of: inner, with: blueIcon)

        await library.scheduleIconRefresh(for: outer.path)?.value

        try assertShows(blueIcon, inner, "Simulator is its own cell, but an Xcode update changes it")
        XCTAssertTrue(library.iconSlot(for: neighbour.path).icon === neighbourIcon)
    }

    // MARK: - Interrupted refreshes

    /// A cancelled load can write its cache files without publishing. The refresh that replaced it
    /// must not read those files as "nothing to do".
    func testARefreshThatInterruptsAnotherAlwaysPublishes() async throws {
        let app = try makeApp("Interrupted.app", icon: darkIcon)
        library.setApplications([app])
        let shown = library.iconSlot(for: app.path).icon

        let first = library.refreshIconTask(for: app.path)
        let second = library.refreshIconTask(for: app.path, onlyIfStale: true)
        await first.value
        await second.value

        XCTAssertEqual(systemDecodes.count, 1)
        XCTAssertFalse(library.iconSlot(for: app.path).icon === shown)
    }

    // MARK: - Entries from older versions

    func testAnEntryWithoutAFingerprintIsKeptAndStartsNoticingEdits() throws {
        let app = try makeApp("Legacy.app", icon: darkIcon)
        let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let meta = caches.appendingPathComponent("MacMuster/icons-v4", isDirectory: true).appendingPathComponent(
            IconCacheManager.shared.cacheKey(for: app.path, appearance: IconAppearance.current) + ".meta", isDirectory: false)
        var entry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: meta)) as? [String: Any])
        XCTAssertNotNil(entry.removeValue(forKey: "iconFingerprint"), "Precondition: new entries carry one")
        try JSONSerialization.data(withJSONObject: entry).write(to: meta)

        XCTAssertEqual(status(app), .current, "Upgrading must not re-decode the whole library")
        try replaceIcon(of: app, with: blueIcon)
        XCTAssertEqual(status(app), .stale, "The first check must have recorded a baseline")
    }

    func testIconNamesCannotPointOutsideTheBundle() throws {
        let app = try makeApp("Hostile.app", icon: darkIcon)
        let plist = ["CFBundleIconFile": "../../../Outside"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: app.path + "/Contents/Info.plist"))
        try FileManager.default.copyItem(atPath: blueIcon, toPath: root + "/Outside.icns")

        XCTAssertEqual(IconCacheManager.shared.currentIconFingerprint(for: app.path)?.artwork, "")
    }
}
