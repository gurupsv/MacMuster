import XCTest
@testable import MacMuster

/// Covers issue #13: an app updated in place keeps its path and its name, so a rescan whose only
/// difference is that bundle's mtime preserved the icon already decoded
/// (`IconService.applicationsPreservingLoadedIcons`), and `loadMissingIcons` only ever fills in
/// *missing* icons. The grid therefore kept drawing the pre-update raster until the six-hourly
/// `refreshCachedIcons` sweep (or a manual "Refresh Now") came round.
///
/// The refresh that notices the moved mtime must re-decode exactly that app's icon in the same
/// pass, and must leave the icons of apps whose mtime did not move alone — no per-app mtime sweep.
///
/// These drive a real temp directory through the real scanner, so the mtime the code compares is
/// the one on disk, not a fixture value.
@MainActor
final class UpdatedAppIconRefreshTests: XCTestCase {

    private var testDir: String!
    private var updatedPath: String!
    private var stablePath: String!
    private var library: LibraryScanState!

    /// A whole second, deliberately: `IconCacheManager` compares bundle mtimes at second
    /// granularity, and an installer writing a bundle lands on a whole second here too.
    private let baseMtime = Date(timeIntervalSince1970: 1_600_000_000)

    override func setUp() async throws {
        clearAllUserDefaultsState()
        library = LibraryScanState()
        library.isLoading = false
        // A real, owned, non-symlinked directory: `isValidCustomDirectory` rejects symlinks, and
        // the raw temp path resolves through one on macOS (`/var` → `/private/var`).
        let tempRoot = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
        testDir = (tempRoot as NSString).appendingPathComponent("MacMusterIconRefreshTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: testDir, withIntermediateDirectories: true)
        updatedPath = try makeAppBundle(named: "Updated.app")
        stablePath = try makeAppBundle(named: "Stable.app")
        // Both bundles start at the same known mtime, so the update below is the only thing that
        // moves in the flow each test sets up.
        try setMtime(baseMtime, ofBundle: updatedPath)
        try setMtime(baseMtime, ofBundle: stablePath)
    }

    override func tearDown() async throws {
        library.cleanupTimerAndObservers()
        library = nil
        // Drop the cache entries this test created under its random temp paths.
        IconCacheManager.shared.pruneDeletedApps(currentAppPaths: [])
        if let testDir { try? FileManager.default.removeItem(atPath: testDir) }
        clearAllUserDefaultsState()
    }

    // MARK: - Helpers

    /// A minimal but valid `.app` bundle: `ApplicationScanner` skips a bundle that has no
    /// `Contents` directory, treating it as broken.
    private func makeAppBundle(named name: String) throws -> String {
        let bundlePath = (testDir as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(
            atPath: (bundlePath as NSString).appendingPathComponent("Contents"),
            withIntermediateDirectories: true
        )
        return bundlePath
    }

    private func setMtime(_ date: Date, ofBundle path: String) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
    }

    /// The icon the grid draws for `path`, taken from the catalog the cells read.
    private func icon(for path: String) -> NSImage? {
        library.appPathIndex[path]?.icon
    }

    /// Runs the first scan (triggered by adding the temp directory) and waits until both bundles
    /// are on screen *with* icons, so the "before" state is a fully loaded grid rather than a
    /// catalog whose icons are still arriving in a background batch.
    private func scanInitialLibrary() async {
        library.customDirectories = [testDir]
        let ready = await pollUntil(timeout: 60) {
            self.icon(for: self.updatedPath) != nil && self.icon(for: self.stablePath) != nil
        }
        XCTAssertTrue(ready, "setup: both bundles should be scanned and have their icons loaded")
    }

    private func pollUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    // MARK: - The regression

    func testTheRescanThatNoticesAnInPlaceUpdateReDecodesThatAppsIcon() async throws {
        await scanInitialLibrary()
        let updatedIconBefore = try XCTUnwrap(icon(for: updatedPath))
        let stableIconBefore = try XCTUnwrap(icon(for: stablePath))
        let stableSlotBefore = library.iconSlot(for: stablePath).icon
        let appearance = IconAppearance.current

        // An updater rewrites the bundle in place: same path, same name, new mtime — and, as is
        // typical of an app update, a new icon.
        try setMtime(baseMtime.addingTimeInterval(3600), ofBundle: updatedPath)

        await library.refreshDisplayOrder(reason: .fileSystemEvent)

        let updatedIconAfter = try XCTUnwrap(icon(for: updatedPath),
            "the app must still be displayed after the update")
        XCTAssertFalse(updatedIconAfter === updatedIconBefore,
            "The rescan that observed the update must re-decode the icon instead of carrying the pre-update raster forward")
        XCTAssertFalse(library.iconSlot(for: updatedPath).icon === updatedIconBefore,
            "The updated app's cell must be told about the new icon, or the grid keeps drawing the old one")
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: updatedPath, appearance: appearance),
            "The re-decoded icon must be re-cached under the bundle's new mtime; an entry still stamped with the old mtime reads as stale")

        // Targeting: a bundle whose mtime did not move must not be re-decoded at all.
        XCTAssertTrue(icon(for: stablePath) === stableIconBefore,
            "An app that was not updated must keep its decoded icon — refreshing it would be a needless re-decode of the whole library")
        XCTAssertTrue(library.iconSlot(for: stablePath).icon === stableSlotBefore,
            "An untouched app's cell must not be invalidated by another app's update")
    }

    /// The re-decode is keyed on the same second-granularity comparison the icon cache uses, so a
    /// sub-second mtime blip — which `IconCacheManager` reads as "unchanged" — must not cost a
    /// decode. Guards against the fix widening into an unconditional re-decode on every rescan.
    func testASubSecondMtimeBlipDoesNotReDecodeTheIcon() async throws {
        await scanInitialLibrary()
        let iconBefore = try XCTUnwrap(icon(for: updatedPath))

        try setMtime(baseMtime.addingTimeInterval(0.25), ofBundle: updatedPath)

        await library.refreshDisplayOrder(reason: .fileSystemEvent)

        XCTAssertTrue(icon(for: updatedPath) === iconBefore,
            "A sub-second mtime change is invisible to the cache's second-granularity check, so it must not trigger a re-decode")
    }
}
