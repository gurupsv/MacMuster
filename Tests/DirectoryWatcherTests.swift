import XCTest
@testable import MacMuster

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

    // MARK: - onBundleChange routing (app-update icon refresh signal)

    /// A change *inside* an app bundle — exactly what an in-place update rewriting a bundle's
    /// resources reports — must reach `onBundleChange` with the containing bundle, while staying
    /// off the rescan path. Regression pin for the original bug: this class of event used to be
    /// dropped entirely (the old guard filtered every `.app`-internal path before either callback),
    /// so an updated app waited up to six hours for its icon refresh.
    func testInBundleChangeReportsTheBundleAndDoesNotTriggerRescan() throws {
        let rescanFired = expectation(description: "rescan fired")

        var reportedBundles: [String] = []
        let reported = expectation(description: "bundle change reported")
        reported.assertForOverFulfill = false

        let watcher = DirectoryWatcher(
            onChange: { rescanFired.fulfill() },
            onBundleChange: { paths in
                reportedBundles.append(contentsOf: paths)
                reported.fulfill()
            })
        watcher.start(paths: [tempDir.path])
        defer { watcher.stop() }

        // FSEvents needs a moment to arm before it will report anything.
        Thread.sleep(forTimeInterval: 0.3)

        let bundle = tempDir.appendingPathComponent("Updating.app", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)

        // The "update": a separate process rewrites a file inside the existing bundle (the stream
        // sets IgnoreSelf, so writes from this test process would be invisible by design).
        let rewritten = bundle.appendingPathComponent("Contents/Resources/updated.dat")
        try FileManager.default.createDirectory(
            at: rewritten.deletingLastPathComponent(), withIntermediateDirectories: true)
        let write = Process()
        write.executableURL = URL(fileURLWithPath: "/bin/sh")
        write.arguments = ["-c", "echo updated > '\(rewritten.path)'"]
        try write.run()
        write.waitUntilExit()

        wait(for: [reported], timeout: 10)

        // Compare against the resolved path: FSEvents reports real paths, and on this machine a
        // temp root can sit behind a symlink (`/var` → `/private/var`).
        let canonicalBundle = try XCTUnwrap(DirectoryWatcher.canonicalPath(bundle.path))
        XCTAssertTrue(reportedBundles.contains(canonicalBundle),
            "An in-bundle rewrite must be reported as the containing bundle, got \(reportedBundles)")

        // A stray rescan callback would arrive on this same serial queue right after the bundle
        // report, so it is already settled by the time `onBundleChange` returns: a zero-timeout
        // wait reports `.fulfilled` if one fired and `.timedOut` (still pending) if none did. The
        // inverted-expectation form would be ambiguous here — a zero-timeout wait on a *pending*
        // expectation reports `.timedOut` whether or not the flag is inverted.
        XCTAssertEqual(XCTWaiter().wait(for: [rescanFired], timeout: 0), .timedOut,
            "Bundle-internal churn must not trigger a full directory rescan")
    }

    /// A change outside any bundle — an install/removal event — keeps the old routing exactly:
    /// `onChange` fires and `onBundleChange` stays silent. Pins that the new callback did not
    /// widen the rescan trigger or invent spurious bundle reports for plain directory churn.
    func testNonBundleChangeTriggersRescanOnly() {
        let fired = expectation(description: "rescan fired")

        // Both captured from the watcher's background queue; the bundle list is only ever read
        // after `onChange` fires (same serial queue, so no race), and stray reports are counted
        // under a lock.
        var reportedBundles: [String] = []
        let strays = StrayCounter()

        let watcher = DirectoryWatcher(
            onChange: { fired.fulfill() },
            onBundleChange: { paths in
                // Not an inverted expectation (a zero-timeout wait on a pending one reports
                // `.timedOut` either way): record the violation and count it.
                reportedBundles.append(contentsOf: paths)
                strays.increment()
            })
        watcher.start(paths: [tempDir.path])
        defer { watcher.stop() }

        // FSEvents needs a moment to arm before it will report anything.
        Thread.sleep(forTimeInterval: 0.3)

        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        mkdir.arguments = ["-p", tempDir.appendingPathComponent("Fresh Vendor").path]
        try? mkdir.run()
        mkdir.waitUntilExit()

        wait(for: [fired], timeout: 10)

        // A stray bundle report would arrive on this same serial queue right after `onChange`;
        // give it a moment, then assert none came.
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(strays.count, 0,
            "A change outside any bundle must not be reported via onBundleChange (got \(reportedBundles))")
    }

    /// Tiny lock-guarded counter for cross-thread stray-callback detection.
    private final class StrayCounter {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: - enclosingAppBundles (pure classification)

    /// The containing bundle for an in-bundle path — the case that decides which app's icon a
    /// dropped rescan event should refresh.
    func testEnclosingAppBundlesReturnsTheContainingBundle() {
        XCTAssertEqual(DirectoryWatcher.enclosingAppBundles("/Applications/Foo.app/Contents/Resources/icon.icns"),
            ["/Applications/Foo.app"],
            "An in-bundle path must resolve to its containing bundle")
    }

    /// Nested bundles (an app shipping another `.app`) report every containing bundle, outermost
    /// first — the order callers see when a batch touches both.
    func testEnclosingAppBundlesReturnsNestedBundlesOutermostFirst() {
        XCTAssertEqual(
            DirectoryWatcher.enclosingAppBundles("/Applications/Outer.app/Contents/Helpers/Inner.app/Contents/MacOS/bin"),
            ["/Applications/Outer.app", "/Applications/Outer.app/Contents/Helpers/Inner.app"],
            "Nested bundles must all be reported, outermost first")
    }

    /// FSEvents reports a created/replaced/removed bundle by the bundle's own path — with and
    /// without the trailing slash it uses for directories. Both must resolve to the bundle itself.
    func testEnclosingAppBundlesHandlesBundleNamedPathsWithAndWithoutTrailingSlash() {
        XCTAssertEqual(DirectoryWatcher.enclosingAppBundles("/Applications/Foo.app"), ["/Applications/Foo.app"],
            "A bare .app path names the bundle itself")
        XCTAssertEqual(DirectoryWatcher.enclosingAppBundles("/Applications/Foo.app/"), ["/Applications/Foo.app"],
            "The trailing-slash form FSEvents sends must classify identically")
    }

    /// Plain directories — including the scan root where installs land — belong to no bundle.
    func testEnclosingAppBundlesReturnsNothingForPlainDirectories() {
        XCTAssertEqual(DirectoryWatcher.enclosingAppBundles("/Applications"), [],
            "The scan root is not inside any bundle")
        XCTAssertEqual(DirectoryWatcher.enclosingAppBundles("/Applications/SomeVendor"), [],
            "A vendor subdirectory is not a bundle")
    }

    /// Dotfiles and hidden directories are never bundles; the batch-level dotfile filter already
    /// drops them, but the helper must not classify one as a bundle either.
    func testEnclosingAppBundlesIgnoresDotComponents() {
        XCTAssertEqual(DirectoryWatcher.enclosingAppBundles("/Applications/.hidden"), [],
            "A hidden directory is not an app bundle")
        XCTAssertEqual(DirectoryWatcher.enclosingAppBundles(""), [],
            "An empty path has no components and must classify as nothing")
    }
}
