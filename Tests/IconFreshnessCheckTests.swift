import XCTest
import AppKit
@testable import MacMuster

/// Covers the targeted icon-freshness path added for "refresh an app's icon when it is updated
/// and when the app is clicked": `LibraryScanState.refreshIconsIfStale(for:)` (the per-path
/// counterpart to the six-hourly `refreshCachedIcons` sweep, hooked into the FSEvents rescan)
/// and `scheduleIconFreshnessCheck(for:)` / `recordAppLaunch(at:)` (the click hook).
@MainActor
final class IconFreshnessCheckTests: XCTestCase {

    private var library: LibraryScanState!
    private var paths: [String] = []

    override func setUp() async throws {
        clearAllUserDefaultsState()
        IconCacheManager.shared.clearAll()
        library = LibraryScanState()
        paths = []
    }

    override func tearDown() async throws {
        // Cancels any in-flight freshness tasks the tests left running.
        library.cleanupTimerAndObservers()
        library = nil
        for path in paths { try? FileManager.default.removeItem(atPath: path) }
        paths = []
        IconCacheManager.shared.clearAll()
        clearAllUserDefaultsState()
    }

    // MARK: - Builders

    /// A real directory stands in for an app bundle — the cache keys on its mtime, and a temp
    /// dir keeps the test off real bundles (touching /System/Applications is not an option).
    private func makeBundle() throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("Freshness-\(UUID().uuidString).app").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        paths.append(path)
        return path
    }

    /// The bundle's icon file. `NSWorkspace.icon(forFile:)` — what the forced re-decode draws —
    /// resolves a directory with no icon resource to the generic folder icon, which is identical
    /// under every appearance; an empty dir would make "icon changed" unobservable and let the
    /// stale-icon test pass vacuously. A 1×1 red PNG gives the bundle its own distinguishable
    /// icon (and `cachedIcon`'s validation only ever compares mtimes, never file contents).
    private func writeRedIconFile(into dir: String) throws {
        let png = makeBitmap(px: 64, color: .red)
        guard let tiff = png.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else {
            XCTFail("Could not encode the test icon PNG")
            return
        }
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("icon.icns"))
    }

    /// The mtime the cache entry was stamped with, read through the same primitive the code under
    /// test uses. Asserting against this (rather than a second `currentBundleModificationTime`
    /// call) keeps the precondition check from being tautological.
    private func cachedMtime(_ path: String) -> Date? { IconCacheManager.shared.cachedMtime(for: path) }

    private func bundleMtime(_ path: String) -> Date? { IconCacheManager.shared.currentBundleModificationTime(for: path) }

    private func makeApp(_ name: String, at path: String) -> Application {
        Application(id: path, name: name, path: path, icon: nil, installationDate: Date(),
                   isFolder: false, containedApps: nil, bundleDescription: nil)
    }

    /// A solid red bitmap big enough that a forced re-decode of the *new* green icon is
    /// distinguishable from the cached one (see `isRedIcon`).
    private func makeBitmap(px: Int, color: NSColor) -> NSImage {
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: px, height: px))
        return NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: px, height: px))
    }

    /// True when the image's pixels are red — i.e. it came from `redIcon`, not a re-decode of
    /// anything else. The cache hands back compressed PNGs, so read through `cgImage`.
    private func isRedIcon(_ image: NSImage?) -> Bool {
        guard let cg = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        // Premultiplied red ≈ (255, 0, 0); green ≈ (0, 128, 0). Compare the dominant channel.
        return Int(pixel[0]) > Int(pixel[1]) + 64
    }

    /// Polls until `condition` holds or the deadline passes — waiting on a real completion
    /// signal for fire-and-forget tasks, never a fixed sleep as the only mechanism.
    private func waitUntil(timeout: TimeInterval = 5.0, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            await Task.yield()
        }
    }

    // MARK: - refreshIconsIfStale: staleness detection

    func testRefreshIconsIfStaleReDecodesWhenBundleMtimeChanged() async throws {
        // Regression for the reported bug: an updated app kept its old icon until the six-hourly
        // sweep. This pins that a changed bundle mtime forces a re-decode on demand instead.
        let path = try makeBundle()
        try writeRedIconFile(into: path)
        let redIcon = makeBitmap(px: 64, color: .red)

        // Cache the "old" icon and record it against the bundle's current mtime, exactly as an
        // FSEvents-driven rescan would leave state after an app was updated.
        IconCacheManager.shared.cacheIcon(redIcon, for: path, appearance: .light)
        XCTAssertEqual(cachedMtime(path), bundleMtime(path),
                       "Precondition: cache mtime matches the bundle")

        library.setApplications([makeApp("Fresh", at: path)])
        let slot = library.iconSlot(for: path)
        slot.icon = redIcon

        // The update lands: rewrite the bundle so its mtime moves.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: path)

        await library.refreshIconsIfStale(for: [path])

        let refreshed = slot.icon
        XCTAssertFalse(isRedIcon(refreshed),
                       "A changed bundle mtime must force a re-decode; the cached red icon should be gone")
        XCTAssertEqual(cachedMtime(path), bundleMtime(path),
                       "The cache mtime must advance to the bundle's current one after the refresh")
    }

    func testRefreshIconsIfStaleIsNoOpWhenMtimesMatch() async throws {
        // The cheap path that makes running this on every FSEvents batch and click acceptable:
        // when nothing changed, no decode happens — a fresh icon stays untouched.
        let path = try makeBundle()
        let redIcon = makeBitmap(px: 64, color: .red)

        IconCacheManager.shared.cacheIcon(redIcon, for: path, appearance: .light)
        library.setApplications([makeApp("Fresh", at: path)])
        let slot = library.iconSlot(for: path)
        slot.icon = redIcon

        await library.refreshIconsIfStale(for: [path])

        XCTAssertTrue(isRedIcon(slot.icon),
                      "With matching mtimes nothing should be re-decoded; the cached icon must survive")
    }

    func testRefreshIconsIfStaleIgnoresSubSecondMtimeDifference() async throws {
        // Whole-second comparison deliberately mirrors `cachedIcon`'s validation: a sub-second
        // difference must not trigger a re-decode the cache itself would call fresh.
        let path = try makeBundle()
        let redIcon = makeBitmap(px: 64, color: .red)

        IconCacheManager.shared.cacheIcon(redIcon, for: path, appearance: .light)
        library.setApplications([makeApp("Fresh", at: path)])
        let slot = library.iconSlot(for: path)
        slot.icon = redIcon

        // Move the mtime by 500 ms — inside the same whole second only if truncation lands it
        // there, so pin both dates to a known whole-second base first.
        let base = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: base], ofItemAtPath: path)
        IconCacheManager.shared.cacheIcon(redIcon, for: path, appearance: .light) // record `base`
        try FileManager.default.setAttributes(
            [.modificationDate: base.addingTimeInterval(0.5)], ofItemAtPath: path)

        await library.refreshIconsIfStale(for: [path])

        XCTAssertTrue(isRedIcon(slot.icon),
                      "A 0.5 s mtime drift must not force a re-decode (whole-second comparison)")
    }

    func testRefreshIconsIfStaleWithUnknownPathIsNoOp() async throws {
        // Paths that are not in the library index (removed app, folder tile) must be skipped
        // without touching the cache or crashing.
        let known = try makeBundle()
        library.setApplications([makeApp("Known", at: known)])

        await library.refreshIconsIfStale(for: ["/nonexistent/Freshness-Missing.app"])

        XCTAssertTrue(library.displayOrder.contains { $0.path == known },
                      "Library state must be untouched by an unknown path")
    }

    func testRefreshIconsIfStaleWithEmptyPathsIsNoOp() async throws {
        // Edge case: the FSEvents hook passes `displayOrder.map(\.path)`, which is empty on a
        // machine with no apps; the call must return without doing anything.
        await library.refreshIconsIfStale(for: [])
        XCTAssertTrue(library.displayOrder.isEmpty)
    }

    func testRefreshIconsIfStaleOnlyTouchesStaleAppsInBatch() async throws {
        // Mixed batch: one app updated, one untouched. The stale one is re-decoded; the fresh
        // one keeps its cached icon — proving per-path staleness, not a whole-batch sweep.
        let stalePath = try makeBundle()
        let freshPath = try makeBundle()
        // Only the "updated" bundle gets its own icon file, so a forced re-decode of it draws a
        // visibly different icon than the cached one (see `writeRedIconFile`).
        try writeRedIconFile(into: stalePath)

        let redIcon = makeBitmap(px: 64, color: .red)
        IconCacheManager.shared.cacheIcon(redIcon, for: stalePath, appearance: .light)
        IconCacheManager.shared.cacheIcon(redIcon, for: freshPath, appearance: .light)

        library.setApplications([makeApp("Stale", at: stalePath), makeApp("Fresh", at: freshPath)])
        let staleSlot = library.iconSlot(for: stalePath)
        let freshSlot = library.iconSlot(for: freshPath)
        staleSlot.icon = redIcon
        freshSlot.icon = redIcon

        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(7200)], ofItemAtPath: stalePath)

        await library.refreshIconsIfStale(for: [stalePath, freshPath])

        XCTAssertFalse(isRedIcon(staleSlot.icon), "The updated app must be re-decoded")
        XCTAssertTrue(isRedIcon(freshSlot.icon), "The untouched app must keep its cached icon")
    }

    func testRefreshIconsIfStaleTreatsUncachedAppAsNotStale() async throws {
        // Documented assumption of the fix: an app with no cache entry at all is "not stale" —
        // nothing was cached, so nothing stale can be shown; the normal load path decodes it.
        // The targeted refresh must not force a decode for it, which would defeat the
        // cheap-per-click / per-FSEvents-batch contract.
        let path = try makeBundle()
        library.setApplications([makeApp("NeverCached", at: path)])
        let slot = library.iconSlot(for: path)

        // Even with the bundle mtime moving, no `.meta` entry means nothing to refresh against.
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: path)

        await library.refreshIconsIfStale(for: [path])

        XCTAssertNil(slot.icon,
                      "An app with no cache entry must not be re-decoded by the targeted refresh")
    }

    // MARK: - scheduleIconFreshnessCheck / recordAppLaunch dedupe

    /// Reads a private property of the library through reflection — the in-flight bookkeeping is
    /// intentionally not part of the public surface, and there are no mocks in this repo.
    private func inFlightPaths(_ state: LibraryScanState) -> Set<String> {
        let mirror = Mirror(reflecting: state)
        guard let child = mirror.children.first(where: { $0.label == "iconFreshnessPathsInFlight" }),
              let set = child.value as? Set<String> else {
            return ["<reflection failed>"] // makes the failure message explicit instead of empty-passing
        }
        return set
    }

    func testScheduleIconFreshnessCheckDeduplicatesPerPath() async throws {
        // Repeated clicks on one app must not stack duplicate checks while one is in flight.
        let path = try makeBundle()
        library.setApplications([makeApp("Clicky", at: path)])

        library.scheduleIconFreshnessCheck(for: [path])
        library.scheduleIconFreshnessCheck(for: [path])
        library.scheduleIconFreshnessCheck(for: [path])

        XCTAssertEqual(inFlightPaths(library), [path],
                       "One in-flight check per path, no matter how many clicks arrive first")
    }

    func testScheduleIconFreshnessCheckTracksDistinctPathsSeparately() async throws {
        let a = try makeBundle()
        let b = try makeBundle()
        library.setApplications([makeApp("A", at: a), makeApp("B", at: b)])

        library.scheduleIconFreshnessCheck(for: [a, b])

        XCTAssertEqual(inFlightPaths(library), [a, b], "Each path gets its own in-flight entry")
    }

    func testRecordAppLaunchSchedulesOneInFlightCheckPerPath() async throws {
        // The click hook itself: both launch paths funnel through `recordAppLaunch`, so this is
        // where "when app is clicked" lands.
        let path = try makeBundle()
        library.setApplications([makeApp("Clicked", at: path)])

        library.recordAppLaunch(at: path)
        library.recordAppLaunch(at: path)

        XCTAssertEqual(inFlightPaths(library), [path],
                       "recordAppLaunch must schedule exactly one in-flight check per path")
    }

    func testScheduleIconFreshnessCheckClearsInFlightAfterCompletion() async throws {
        // The self-cleaning contract: once the check finishes, a later click may schedule again.
        let path = try makeBundle()
        library.setApplications([makeApp("Done", at: path)])

        library.scheduleIconFreshnessCheck(for: [path])
        await waitUntil { !self.inFlightPaths(self.library).contains(path) }

        XCTAssertFalse(inFlightPaths(library).contains(path),
                       "The in-flight entry must remove itself when the check finishes")
    }

    func testCleanupCancelsInFlightFreshnessChecks() async throws {
        // Lifecycle: quitting (or a settings teardown) must not leave freshness tasks running.
        let path = try makeBundle()
        library.setApplications([makeApp("Quitter", at: path)])

        library.scheduleIconFreshnessCheck(for: [path])
        XCTAssertEqual(inFlightPaths(library), [path], "Precondition: a check is in flight")

        library.cleanupTimerAndObservers()

        XCTAssertTrue(inFlightPaths(library).isEmpty,
                      "cleanupTimerAndObservers must cancel and clear all in-flight checks")
    }
}