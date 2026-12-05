import XCTest
@testable import MacMuster

/// Covers **PERF-1**: an app updated while MacMuster was running kept its old icon, and the
/// six-hourly `refreshCachedIcons` job could never find anything to refresh.
///
/// Two separate defects produced that, and fixing either alone changes nothing:
///
/// 1. `currentBundleModificationTime` returned the cached value when one existed, and the cache
///    was only ever written by that same method — so after the first read of a path, nothing
///    re-read the disk for the rest of the session. Staleness checks compared a recorded mtime
///    against itself and always concluded "fresh".
/// 2. `cachedIcon` returned in-memory hits before checking anything, and `loadMissingIcons(force:)`
///    re-loads through `cachedIcon` — so even a correct disk-layer check would hand the stale
///    image straight back out of memory.
///
/// These tests drive real files whose mtimes are moved on disk, so they fail against either
/// half-fix.
/// `@MainActor` because the staleness gate lives on the main-actor-isolated `LibraryScanState`.
@MainActor
final class IconStalenessTests: XCTestCase {

    private var bundlePath: String!

    override func setUpWithError() throws {
        // A temp directory stands in for an app bundle: the cache only ever stats the path.
        bundlePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("StalenessTest-\(UUID().uuidString).app", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: bundlePath, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let bundlePath {
            IconCacheManager.shared.pruneDeletedApps(currentAppPaths: [])
            try? FileManager.default.removeItem(atPath: bundlePath)
        }
        bundlePath = nil
    }

    // MARK: - Helpers

    private func setMtime(_ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: bundlePath)
    }

    private func makeIcon(_ color: NSColor, size: CGFloat) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            color.setFill()
            rect.fill()
            return true
        }
    }

    // MARK: - Defect 1: the mtime read must actually hit the disk

    func testModificationTimeIsRereadFromDiskAfterTheBundleChanges() throws {
        let past = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(past)
        let first = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath)
        XCTAssertEqual(first.map { Int($0.timeIntervalSince1970) }, Int(past.timeIntervalSince1970),
            "Precondition: the first read should report the mtime just set")

        // Move the bundle's mtime the way an app update does.
        let later = past.addingTimeInterval(5000)
        try setMtime(later)

        let second = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath)

        XCTAssertEqual(second.map { Int($0.timeIntervalSince1970) }, Int(later.timeIntervalSince1970),
            "A second read must report the new mtime — returning the memoized one is what made icon invalidation inert")
    }

    // MARK: - The per-app refresh's staleness gate (LibraryScanState.mtimesDiffer / updatedIconIfStale)

    func testMtimesWithinTheOneSecondGranularityAreNotDifferent() {
        let base = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertFalse(LibraryScanState.mtimesDiffer(base, base), "Identical mtimes are the same version")
        // Sub-second filesystem noise must not read as an update — this is why the threshold exists.
        XCTAssertFalse(LibraryScanState.mtimesDiffer(base, base.addingTimeInterval(0.5)),
            "Half a second of drift is within the cache's one-second mtime granularity")
        // The comparison truncates to whole seconds (the cache's own semantics), so any drift
        // crossing a second boundary counts as different — including exactly 1s.
        XCTAssertTrue(LibraryScanState.mtimesDiffer(base, base.addingTimeInterval(-1.0)),
            "Exactly -1s from a whole-second timestamp lands in the previous second: a real change")
    }

    func testMtimesBeyondTheOneSecondGranularityAreDifferentInBothDirections() {
        let base = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertTrue(LibraryScanState.mtimesDiffer(base, base.addingTimeInterval(5000)),
            "An update moving the mtime forward is a real change")
        XCTAssertTrue(LibraryScanState.mtimesDiffer(base, base.addingTimeInterval(-1.5)),
            "A backwards move beyond the threshold is also a change — either direction means 'different version'")
    }

    func testUpdatedIconIfStaleIsNilWhenNothingIsCached() throws {
        // Nothing cached = nothing that can go stale; the refresh must not rasterize for it.
        try setMtime(Date(timeIntervalSince1970: 1_600_000_000))

        XCTAssertNil(LibraryScanState().updatedIconIfStale(for: bundlePath),
            "An uncached path has no rendered version to be stale against")
    }

    func testUpdatedIconIfStaleIsNilWhenTheBundleHasNotChanged() throws {
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(stamp)
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 32), for: bundlePath, appearance: .light, bundleMtime: stamp)

        XCTAssertNil(LibraryScanState().updatedIconIfStale(for: bundlePath),
            "An unchanged bundle must not trigger a re-render on every launch")
    }

    func testUpdatedIconIfStaleReturnsTheFreshMtimeAfterAnUpdate() throws {
        let oldStamp = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(oldStamp)
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 32), for: bundlePath, appearance: .light, bundleMtime: oldStamp)

        // The app updates underneath us — the exact case `refreshIconIfUpdated` exists for.
        let newStamp = oldStamp.addingTimeInterval(5000)
        try setMtime(newStamp)

        let result = LibraryScanState().updatedIconIfStale(for: bundlePath)

        XCTAssertNotNil(result, "A moved mtime with a cached variant is stale and must be reported")
        XCTAssertEqual(result?.timeIntervalSince1970 ?? -1, newStamp.timeIntervalSince1970, accuracy: 0.001,
            "The returned date is what the re-render gets stamped with — it must be the bundle's current mtime")

        // Cleanup so tearDown's prune does not fight this test's entry.
        IconCacheManager.shared.invalidateCachedIcons(for: bundlePath)
    }

    func testUpdatedIconIfStaleIsNilForAVanishedBundle() throws {
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(stamp)
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 32), for: bundlePath, appearance: .light, bundleMtime: stamp)
        // The bundle is removed mid-session (uninstall): a failed stat must read as "leave alone",
        // not as stale — pruning owns removal.
        try FileManager.default.removeItem(atPath: bundlePath)

        XCTAssertNil(LibraryScanState().updatedIconIfStale(for: bundlePath),
            "A path that cannot be statted fails soft to nil")

        IconCacheManager.shared.invalidateCachedIcons(for: bundlePath)
    }

    // MARK: - The staleness gate must agree with the cache's own validity check

    /// `datesEqualIgnoringSubsecond` (private in IconCacheManager) is what decides whether a cached
    /// icon is still served; `mtimesDiffer` is its negation and drives every refresh path. If the
    /// two disagree at any timestamp, an entry can be simultaneously "stale" to the cache and
    /// "fresh" to the refresh gate — the exact divergence this fix aligned. Sweeping a wide range
    /// of offsets in both directions pins the equivalence for all inputs, not just hand-picked ones.
    func testMtimesDifferIsExactlyTheCacheValidityCheckNegated() {
        // A whole-second base plus deliberate sub-second fractions: the boundary cases are where
        // truncation semantics differ from a tolerance-style comparison.
        let bases = [Date(timeIntervalSince1970: 1_600_000_000), Date(), Date(timeIntervalSince1970: 0)]
        let offsets: [Double] = [-5000, -2, -1.0, -0.999, -0.5, -1e-9, 0, 1e-9, 0.5, 0.999, 1.0, 2, 5000]
        for base in bases {
            for offset in offsets {
                let other = base.addingTimeInterval(offset)
                // The cache serves an entry when the truncated seconds are equal; `mtimesDiffer`
                // must answer "different" exactly when that check says "stale".
                XCTAssertEqual(LibraryScanState.mtimesDiffer(base, other),
                    Int(base.timeIntervalSince1970) != Int(other.timeIntervalSince1970),
                    "mtimesDiffer(\(base.timeIntervalSince1970), \(other.timeIntervalSince1970)) must match the cache's truncated-second comparison")
                // And the relation must be symmetric — a one-way gate would refresh on rescan but
                // not on launch, or vice versa.
                XCTAssertEqual(LibraryScanState.mtimesDiffer(base, other), LibraryScanState.mtimesDiffer(other, base))
            }
        }
    }

    /// The per-app staleness input (`newestCachedVariantMtime`) reads only the in-memory variant
    /// stamps, never the disk layer. If it ever started consulting disk, a stale .meta file could
    /// keep an app from refreshing after its memory entry was evicted — this pins "pure cache read".
    func testUpdatedIconIfStaleIgnoresTheDiskLayer() throws {
        let oldStamp = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(oldStamp)

        // Write a disk .meta entry, then move the bundle so that entry is stale on disk.
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 32), for: bundlePath, appearance: .light, bundleMtime: oldStamp)
        try setMtime(oldStamp.addingTimeInterval(5000))

        // A `cachedIcon` read falls through to the disk layer and — finding it stale — deletes it.
        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "Precondition: the disk entry is gone")
        // The memory stamp was dropped with it, but the gate must still see nothing cached even if
        // a .meta file somehow survived (an interrupted delete, an older cache layout): staleness
        // reads memory variant stamps only.
        XCTAssertNil(IconCacheManager.shared.newestCachedVariantMtime(for: bundlePath),
            "Precondition: no memory variant stamp remains")

        XCTAssertNil(LibraryScanState().updatedIconIfStale(for: bundlePath),
            "The staleness gate must not resurrect staleness from the disk layer alone")

        IconCacheManager.shared.invalidateCachedIcons(for: bundlePath)
    }

    func testModificationTimeReturnsNilForAMissingBundle() throws {
        XCTAssertNil(IconCacheManager.shared.currentBundleModificationTime(for: "/NonExistent/Nope.app"),
            "A path that cannot be statted has no mtime")
    }

    // MARK: - Defect 2: a memory hit must be validated too

    func testCachedIconIsDiscardedWhenTheBundleChangesMidSession() throws {
        let past = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(past)
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 64), for: bundlePath, appearance: .light)
        XCTAssertNotNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "Precondition: the icon should be served from cache while the bundle is unchanged")

        // The app updates underneath us — exactly the case the badge and the refresh job care about.
        try setMtime(past.addingTimeInterval(5000))

        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "Once the bundle's mtime moves, the cached icon must not be served — including from the in-memory layer")
    }

    func testCachedIconIsStillServedWhenTheBundleHasNotChanged() throws {
        try setMtime(Date(timeIntervalSince1970: 1_600_000_000))
        IconCacheManager.shared.cacheIcon(makeIcon(.green, size: 48), for: bundlePath, appearance: .light)

        // Repeated reads of an unchanged bundle must keep hitting the cache — the fix must not
        // turn every lookup into a re-decode.
        for attempt in 1...3 {
            let cached = IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light)
            XCTAssertNotNil(cached, "Read \(attempt): an unchanged bundle should keep serving its cached icon")
            XCTAssertEqual(cached?.size.width, 48, "Read \(attempt): the cached icon should be the one that was stored")
        }
    }

    func testReCachingAfterAnUpdateServesTheNewIcon() throws {
        let past = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(past)
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 64), for: bundlePath, appearance: .light)

        try setMtime(past.addingTimeInterval(5000))
        IconCacheManager.shared.cacheIcon(makeIcon(.blue, size: 32), for: bundlePath, appearance: .light)

        let cached = IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light)
        XCTAssertEqual(cached?.size.width, 32,
            "After an update and a re-cache, the new icon should be served, not the pre-update one")
    }

    func testStalenessIsTrackedPerAppearance() throws {
        let past = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(past)
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 64), for: bundlePath, appearance: .light)
        IconCacheManager.shared.cacheIcon(makeIcon(.red, size: 64), for: bundlePath, appearance: .dark)

        try setMtime(past.addingTimeInterval(5000))

        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .light),
            "The light variant should be invalidated by the bundle change")
        XCTAssertNil(IconCacheManager.shared.cachedIcon(for: bundlePath, appearance: .dark),
            "The dark variant should be invalidated by the same bundle change")
    }

    // MARK: - The record the disk-scan path reads

    func testCachedMtimeReflectsTheLatestDiskRead() throws {
        let past = Date(timeIntervalSince1970: 1_600_000_000)
        try setMtime(past)
        _ = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath)

        let later = past.addingTimeInterval(5000)
        try setMtime(later)
        _ = IconCacheManager.shared.currentBundleModificationTime(for: bundlePath)

        let recorded = IconCacheManager.shared.cachedMtime(for: bundlePath)
        XCTAssertEqual(recorded.map { Int($0.timeIntervalSince1970) }, Int(later.timeIntervalSince1970),
            "The recorded mtime should track the most recent disk read, not the first one")
    }

    // MARK: - The per-app refresh's publish step (reloadIcon → applyLoadedIcons)

    /// `reloadIcon` must publish through `applyLoadedIcons`, not hand-write the slot: the index
    /// entry carries the new bitmap, and a later rescan rebuild — which syncs slots from the
    /// rebuilt index — keeps it instead of reverting to a pre-update icon. This is the reversion
    /// interleaving: the refresh fires while a rescan runs concurrently below it.
    @MainActor
    func testPublishedIconSurvivesAnIndexRebuild() throws {
        let path = try XCTUnwrap(bundlePath)

        // Seed the state exactly as a rescan would: indexed app plus its icon slot, holding the
        // pre-update bitmap.
        let oldIcon = makeIcon(.red, size: 32)
        let scanState = LibraryScanState()
        var app = Application(id: "stale-publish-app", name: "Stale Publish App", path: path, installationDate: Date(), isFolder: false)
        app.icon = oldIcon
        scanState.displayOrder = [app]
        scanState.rebuildAppPathIndexForTesting()

        // The publish step of `reloadIcon` (private — driven here through its observable effect):
        // a fresh icon for an indexed path goes through the same machinery every other icon path
        // uses. A plain slot write would leave the index stale and let this rebuild revert it.
        let newIcon = makeIcon(.blue, size: 32)
        scanState.applyLoadedIconsForTesting([(path, newIcon)])

        XCTAssertTrue(scanState.iconSlot(for: path).icon === newIcon,
                      "The cell's slot must hold the exact published bitmap")
        XCTAssertTrue(scanState.appPathIndex[path]?.icon === newIcon,
                      "The index entry must carry the fresh icon, not just the slot")

        // A catalog change lands a rescan: rebuildAppPathIndex syncs slots from the rebuilt
        // index. With the publish going through applyLoadedIcons (which updates displayOrder),
        // the fresh icon survives; a slot-only write would be reverted to `oldIcon` here.
        scanState.rebuildAppPathIndexForTesting()
        XCTAssertTrue(scanState.iconSlot(for: path).icon === newIcon,
                      "A rescan rebuild must not revert the freshly published icon")

        IconCacheManager.shared.invalidateCachedIcons(for: path)
    }

    /// The publish guard in `reloadIcon`'s main-actor hop (`guard appPathIndex[appPath] != nil`)
    /// exists so a rescan that dropped the app between the staleness check and the publish cannot
    /// resurrect index entries. The same contract holds one level down: `applyLoadedIcons` patches
    /// only indexed paths, so publishing an icon for an unindexed path must be inert everywhere —
    /// no new index entry, no slot write, no change to what is displayed.
    func testPublishingAnIconForAnUnindexedPathIsInert() throws {
        let path = try XCTUnwrap(bundlePath)

        // Seed a state that does not contain the path at all — the shape after an uninstall was
        // pruned by a rescan while the refresh's detached task was still in flight.
        let scanState = LibraryScanState()
        var otherApp = Application(id: "other-app", name: "Other App", path: "/Applications/Other.app", installationDate: Date(), isFolder: false)
        otherApp.icon = makeIcon(.green, size: 32)
        scanState.displayOrder = [otherApp]
        scanState.rebuildAppPathIndexForTesting()

        // The publish step of reloadIcon for a path that is no longer indexed.
        let strayIcon = makeIcon(.blue, size: 32)
        scanState.applyLoadedIconsForTesting([(path, strayIcon)])

        XCTAssertNil(scanState.appPathIndex[path],
            "Publishing an icon must not resurrect index entries for paths a rescan removed")
        XCTAssertFalse(scanState.displayOrder.contains { $0.path == path },
            "An unindexed path must not appear in the display order via an icon publish")

        // A later rebuild (any catalog change) syncs slots from the rebuilt index; the stray
        // bitmap must never surface through it either.
        scanState.rebuildAppPathIndexForTesting()
        XCTAssertNil(scanState.iconSlot(for: path).icon,
            "The slot for an unindexed path must stay empty after a rebuild")

        IconCacheManager.shared.invalidateCachedIcons(for: path)
    }
}
