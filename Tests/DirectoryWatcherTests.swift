import XCTest
@testable import MacMuster

private final class DirectoryWatcherCallbackRecorder {
    var bundlePaths: [String] = []
    var fullRescanCount = 0
    var changedDirectoryBatches: [[String]] = []
}

final class DirectoryWatcherTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MacMusterWatcherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
    }

    // MARK: - Event filtering

    /// A bundle appearing or disappearing reports the *containing* directory, which must get
    /// through. Churn inside a bundle is an app rewriting its own resources and must not — every
    /// installed app doing that would mean a rescan storm.
    func testOnlyChangesOutsideAppBundlesCountAsInstalls() {
        XCTAssertFalse(DirectoryWatcher.isInsideAppBundle("/Applications"),
            "The scan root itself is where new bundles land")
        XCTAssertFalse(DirectoryWatcher.isInsideAppBundle("/Applications/SomeVendor"),
            "A vendor subdirectory is where nested installs land")
        XCTAssertFalse(DirectoryWatcher.isInsideAppBundle("/Applications/Foo.app"),
            "The bundle directory itself is the install event")

        XCTAssertTrue(DirectoryWatcher.isInsideAppBundle("/Applications/Foo.app/Contents"),
            "Churn inside a bundle is not an install")
        XCTAssertTrue(DirectoryWatcher.isInsideAppBundle("/Applications/Foo.app/Contents/Resources"),
            "Churn deep inside a bundle is not an install")
        XCTAssertTrue(DirectoryWatcher.isInsideAppBundle("/Applications/Xcode.app/Contents/Applications/Simulator.app"),
            "A nested bundle's own path still sits inside an outer bundle")
    }

    /// FSEvents delivers directory paths with a trailing slash, so the filter has to agree with
    /// the format it will actually be fed.
    func testFilterHandlesTheTrailingSlashFSEventsActuallySends() {
        XCTAssertFalse(DirectoryWatcher.isInsideAppBundle("/Applications/"))
        XCTAssertFalse(DirectoryWatcher.isInsideAppBundle("/Applications/Foo.app/"))
        XCTAssertTrue(DirectoryWatcher.isInsideAppBundle("/Applications/Foo.app/Contents/"))
    }

    /// Performance regression: opening `/Applications` in Finder alone writes `.DS_Store` there,
    /// and — since a filesystem-triggered refresh deliberately bypasses the mtime staleness guard
    /// — every such write used to trigger a full rescan of every scan directory about a second
    /// later. None of these can ever be the install/removal this watcher exists to catch, since
    /// `ApplicationScanner` only ever picks up entries whose name ends in ".app".
    func testDotfileChurnIsFilteredOut() {
        XCTAssertTrue(DirectoryWatcher.isDotfileChurn("/Applications/.DS_Store"))
        XCTAssertTrue(DirectoryWatcher.isDotfileChurn("/Applications/.Spotlight-V100"))
        XCTAssertTrue(DirectoryWatcher.isDotfileChurn("/Applications/.localized"))
    }

    func testRealBundleChangesAreNotMistakenForDotfileChurn() {
        XCTAssertFalse(DirectoryWatcher.isDotfileChurn("/Applications"))
        XCTAssertFalse(DirectoryWatcher.isDotfileChurn("/Applications/Foo.app"))
        XCTAssertFalse(DirectoryWatcher.isDotfileChurn("/Applications/SomeVendor/Foo.app"))
    }

    /// A dotfile nested *inside* an unrelated directory (not the changed item's own name) must
    /// still be judged on its own last component, not tripped up by an ancestor.
    func testDotfileChurnOnlyLooksAtTheChangedItemsOwnName() {
        XCTAssertFalse(DirectoryWatcher.isDotfileChurn("/Users/name/.hidden/RealApp.app"),
            "The changed item here is RealApp.app, not the dot-prefixed ancestor directory")
    }

    // MARK: - Live FSEvents delivery

    /// End-to-end: an app bundle appearing must actually wake the watcher. Testing the filter
    /// alone would not catch a stream that never starts, or one whose callback misparses the
    /// paths it is handed.
    ///
    /// The bundle is created by a **separate process** on purpose. The stream sets
    /// `kFSEventStreamCreateFlagIgnoreSelf`, so writes from this process are invisible to it by
    /// design — and a real install always comes from Finder, `installd`, or an installer anyway,
    /// which is exactly what spawning `/bin/mkdir` models.
    func testWatcherFiresWhenAnotherProcessInstallsAnAppBundle() throws {
        let fired = expectation(description: "watcher reported a change")
        fired.assertForOverFulfill = false

        let watcher = DirectoryWatcher { fired.fulfill() }
        watcher.start(paths: [tempDir.path])
        defer { watcher.stop() }

        // FSEvents needs a moment to arm before it will report anything.
        Thread.sleep(forTimeInterval: 0.3)

        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        mkdir.arguments = ["-p", tempDir.appendingPathComponent("Newly Installed.app/Contents").path]
        try mkdir.run()
        mkdir.waitUntilExit()

        wait(for: [fired], timeout: 10)
    }

    /// The watcher must survive being pointed at a symlinked root. FSEvents matches on real
    /// paths and silently delivers nothing for an unresolved one — the failure mode is silence,
    /// not an error, so it needs its own coverage.
    func testWatcherResolvesSymlinkedRoots() throws {
        let realDir = tempDir.appendingPathComponent("real", isDirectory: true)
        let linkDir = tempDir.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let fired = expectation(description: "watcher reported a change through the symlink")
        fired.assertForOverFulfill = false

        let watcher = DirectoryWatcher { fired.fulfill() }
        watcher.start(paths: [linkDir.path])
        defer { watcher.stop() }

        Thread.sleep(forTimeInterval: 0.3)

        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        mkdir.arguments = ["-p", realDir.appendingPathComponent("Installed.app/Contents").path]
        try mkdir.run()
        mkdir.waitUntilExit()

        wait(for: [fired], timeout: 10)
    }

    func testStartIgnoresPathsThatDoNotExist() {
        let watcher = DirectoryWatcher { XCTFail("Nothing should be reported for a missing path") }
        watcher.start(paths: ["/definitely/not/a/real/directory"])
        watcher.stop()
    }

    func testStopIsIdempotent() {
        let watcher = DirectoryWatcher { }
        watcher.start(paths: [tempDir.path])
        watcher.stop()
        watcher.stop()
    }

    // MARK: - Teardown safety

    /// Regression test for a use-after-free: the FSEvents context hands the callback an
    /// *unretained* pointer to `self`. `FSEventStreamInvalidate` stops any new callback from
    /// being scheduled, but one already dispatched to the watcher's own queue can still be
    /// mid-flight — and a caller (`LibraryScanState.cleanupTimerAndObservers`) nils its reference
    /// to the watcher immediately after `stop()` returns. If `stop()` returned while that
    /// callback was still running, the callback would go on dereferencing a pointer to a
    /// deallocated object.
    ///
    /// This drives the race deliberately: the callback sleeps (simulating slow processing) so it
    /// is still in flight when `stop()` is called, and asserts `stop()` does not return until
    /// that callback has actually finished.
    func testStopBlocksUntilAnInFlightCallbackFinishes() throws {
        let callbackStarted = expectation(description: "callback started")
        let callbackFinished = expectation(description: "callback finished")

        let watcher = DirectoryWatcher {
            callbackStarted.fulfill()
            Thread.sleep(forTimeInterval: 0.3)
            callbackFinished.fulfill()
        }
        watcher.start(paths: [tempDir.path])

        // FSEvents needs a moment to arm before it will report anything.
        Thread.sleep(forTimeInterval: 0.3)

        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        mkdir.arguments = ["-p", tempDir.appendingPathComponent("Triggers.app/Contents").path]
        try mkdir.run()
        mkdir.waitUntilExit()

        wait(for: [callbackStarted], timeout: 10)

        // The callback is mid-flight (sleeping) on the watcher's own serial queue right now.
        watcher.stop()

        // A zero-timeout wait reports whether the expectation is *already* fulfilled: if
        // `stop()` returned before the callback finished, this is still pending.
        XCTAssertEqual(XCTWaiter().wait(for: [callbackFinished], timeout: 0), .completed,
            "stop() must not return while its callback is still running, or a caller that frees "
            + "the watcher right after stop() returns can deallocate it out from under that callback")
    }

    // Resource churn must request a targeted refresh instead of disappearing entirely.
    func testBundleResourceChangesRequestTargetedRefreshWithoutFullRescan() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) }
        )

        watcher.handleEvents(["/Applications/Example.app/Contents/Resources/AppIcon.icns"])

        XCTAssertEqual(recorder.bundlePaths, ["/Applications/Example.app"])
        XCTAssertEqual(recorder.fullRescanCount, 0)
    }

    // Repeated resource paths coalesce, while separate bundle installs still request one rescan.
    func testMixedBundleEventsAndInstallEventAreReportedIndependently() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) }
        )

        watcher.handleEvents([
            "/Applications/Example.app/Contents/Resources/Icon.icns",
            "/Applications/Example.app/Contents/Info.plist",
            "/Applications/New.app",
            "/Applications/Another.app"
        ])

        XCTAssertEqual(recorder.bundlePaths.count, 3)
        XCTAssertEqual(Set(recorder.bundlePaths), Set([
            "/Applications/Example.app",
            "/Applications/New.app",
            "/Applications/Another.app"
        ]))
        XCTAssertEqual(recorder.fullRescanCount, 1)
    }

    // Bundle resolution must choose the innermost app and tolerate paths with a trailing slash.
    func testAppBundlePathSelectsInnermostBundle() {
        XCTAssertEqual(
            DirectoryWatcher.appBundlePath(for: "/Applications/Xcode.app/Contents/Applications/Simulator.app/Contents/Resources/Icon.icns"),
            "/Applications/Xcode.app/Contents/Applications/Simulator.app"
        )
        XCTAssertEqual(
            DirectoryWatcher.appBundlePath(for: "/Applications/Example.app"),
            "/Applications/Example.app"
        )
        XCTAssertEqual(
            DirectoryWatcher.appBundlePath(for: "/Applications/Utilities/Terminal.app/Contents/Info.plist/"),
            "/Applications/Utilities/Terminal.app"
        )
    }

    // Non-bundle directory changes report normalized scope and still request a full rescan.
    func testDirectoryOnlyEventsReportNormalizedScopeAndRequestRescan() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) },
            onDirectoryChange: { recorder.changedDirectoryBatches.append($0) }
        )

        watcher.handleEvents(["/Applications/Vendor/../Vendor/Products"])

        XCTAssertEqual(recorder.changedDirectoryBatches.flatMap { $0 }, ["/Applications/Vendor/Products"])
        XCTAssertEqual(recorder.fullRescanCount, 1)
        XCTAssertEqual(recorder.bundlePaths, [])
    }

    // Finder's dotfile writes, at the root or inside a bundle, must reach no callback at all.
    // Otherwise every visit to /Applications would trigger a full rescan.
    func testDotfileOnlyEventsReachNoCallback() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) },
            onDirectoryChange: { recorder.changedDirectoryBatches.append($0) }
        )

        watcher.handleEvents(["/Applications/.DS_Store", "/Applications/Example.app/.DS_Store"])

        XCTAssertEqual(recorder.bundlePaths, [])
        XCTAssertEqual(recorder.changedDirectoryBatches, [])
        XCTAssertEqual(recorder.fullRescanCount, 0)
    }

    // A name that only contains ".app" without the suffix is an ordinary directory, not a bundle.
    func testNamesThatOnlyContainAppAreTreatedAsDirectories() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) },
            onDirectoryChange: { recorder.changedDirectoryBatches.append($0) }
        )

        watcher.handleEvents(["/Applications/Foo.application/Bar"])

        XCTAssertEqual(recorder.bundlePaths, [])
        XCTAssertEqual(recorder.changedDirectoryBatches.flatMap { $0 }, ["/Applications/Foo.application/Bar"])
        XCTAssertEqual(recorder.fullRescanCount, 1)
    }

    // Only writes that can change the icon may re-decode it. The bundle root, Contents, Info.plist,
    // Resources and .icns/.car files qualify; MacOS, Frameworks, signatures and app caches do not.
    func testAffectsAppIconAcceptsOnlyIconRelevantPaths() {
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

    // An app rewriting its own binaries and caches must cost neither a re-decode nor a rescan.
    func testIconIrrelevantBundleWritesNeitherRefreshNorRescan() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) }
        )

        watcher.handleEvents([
            "/Applications/Foo.app/Contents/MacOS/Foo",
            "/Applications/Foo.app/Contents/Library/Caches/x",
        ])

        XCTAssertEqual(recorder.bundlePaths, [])
        XCTAssertEqual(recorder.fullRescanCount, 0)
    }

    // An updater's rewrite of icon inputs coalesces to one refresh for the app, with no rescan.
    func testIconRelevantWritesInOneBatchCoalesceIntoOneRefreshWithoutRescan() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) }
        )

        watcher.handleEvents([
            "/Applications/Foo.app/Contents/Info.plist",
            "/Applications/Foo.app/Contents/Resources/AppIcon.icns",
        ])

        XCTAssertEqual(recorder.bundlePaths, ["/Applications/Foo.app"])
        XCTAssertEqual(recorder.fullRescanCount, 0)
    }

    // The bundle root can mean an install, removal or update: refresh its icon and also rescan,
    // because the rescan refreshes version metadata and the recently-updated badge.
    func testBundleRootEventRequestsBothIconRefreshAndRescan() {
        let recorder = DirectoryWatcherCallbackRecorder()
        let watcher = DirectoryWatcher(
            onChange: { recorder.fullRescanCount += 1 },
            onBundleChange: { recorder.bundlePaths.append($0) }
        )

        watcher.handleEvents(["/Applications/Foo.app/"])

        XCTAssertEqual(recorder.bundlePaths, ["/Applications/Foo.app"])
        XCTAssertEqual(recorder.fullRescanCount, 1)
    }

    // MARK: - Teardown from the watcher's own queue (L11)

    private func installBundle(named name: String) throws {
        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        mkdir.arguments = ["-p", tempDir.appendingPathComponent("\(name).app/Contents").path]
        try mkdir.run()
        mkdir.waitUntilExit()
    }

    private final class WatcherHolder: @unchecked Sendable {
        var watcher: DirectoryWatcher?
    }

    /// `stop()` used to drain its queue with `queue.sync {}` unconditionally. Called from inside
    /// the watcher's own callback, that is a sync onto the current queue, which libdispatch traps
    /// on — this test crashed the test process before the fix.
    func testStopFromInsideItsOwnCallbackDoesNotTrap() throws {
        let stopped = expectation(description: "callback stopped its own watcher and returned")
        stopped.assertForOverFulfill = false
        let holder = WatcherHolder()
        holder.watcher = DirectoryWatcher {
            holder.watcher?.stop()
            stopped.fulfill()
        }
        holder.watcher?.start(paths: [tempDir.path])
        defer { holder.watcher?.stop() }

        Thread.sleep(forTimeInterval: 0.3)
        try installBundle(named: "StopsItself")
        wait(for: [stopped], timeout: 10)
    }

    /// The owner drops its reference while a callback is running, without calling `stop()`. The
    /// callback's own reference is then the last one, so `deinit` runs on the watcher's queue;
    /// its old `stop()` call waited on that same queue. It must instead finish cleanly, and the
    /// stream it leaves behind must not call back into a freed watcher.
    func testReleasingTheWatcherDuringACallbackIsSafe() throws {
        let callbackStarted = expectation(description: "callback started")
        let callbackFinished = expectation(description: "callback finished")
        callbackStarted.assertForOverFulfill = false
        callbackFinished.assertForOverFulfill = false
        let holder = WatcherHolder()
        holder.watcher = DirectoryWatcher {
            callbackStarted.fulfill()
            Thread.sleep(forTimeInterval: 0.3)
            callbackFinished.fulfill()
        }
        holder.watcher?.start(paths: [tempDir.path])

        Thread.sleep(forTimeInterval: 0.3)
        try installBundle(named: "OwnerLetsGo")
        wait(for: [callbackStarted], timeout: 10)

        weak var released = holder.watcher
        holder.watcher = nil
        wait(for: [callbackFinished], timeout: 10)

        // Another event after the watcher is gone reaches a nil target, not freed memory.
        try installBundle(named: "AfterRelease")
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertNil(released, "Nothing — the stream included — should keep the watcher alive")
    }

    /// The owner drops an idle watcher without calling `stop()`. Before L11 the stream's context
    /// held an unretained pointer to the watcher, so an event arriving after that went through
    /// a dangling pointer. Now the watcher must be freed, and a later event must not reach its
    /// closure.
    func testWatcherDroppedWithoutStopIsFreedAndHearsNothingAfterwards() throws {
        let heard = expectation(description: "a freed watcher's closure ran")
        heard.isInverted = true
        let holder = WatcherHolder()
        holder.watcher = DirectoryWatcher { heard.fulfill() }
        holder.watcher?.start(paths: [tempDir.path])
        weak var released = holder.watcher

        holder.watcher = nil
        XCTAssertNil(released, "The stream must not keep the watcher alive")

        try installBundle(named: "AfterOwnerLeft")
        wait(for: [heard], timeout: 2)
    }

    /// `start()` on a running watcher replaces its stream. The old stream must be gone: an
    /// event reaches the closure once, not once per stream ever started.
    func testRestartingKeepsExactlyOneStream() throws {
        let fired = expectation(description: "one callback per event batch")
        fired.expectedFulfillmentCount = 1
        fired.assertForOverFulfill = true
        let watcher = DirectoryWatcher { fired.fulfill() }
        watcher.start(paths: [tempDir.path])
        watcher.start(paths: [tempDir.path])
        watcher.start(paths: [tempDir.path])
        defer { watcher.stop() }

        Thread.sleep(forTimeInterval: 0.3)
        try installBundle(named: "Restarted")
        wait(for: [fired], timeout: 10)
        // Give a leaked second or third stream time to over-fulfill.
        Thread.sleep(forTimeInterval: 1.0)
    }
}
