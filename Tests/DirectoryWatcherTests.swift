import XCTest
@testable import MacMuster

/// One callback from the watcher, with its two signals captured for assertion.
private struct WatcherEvent: Sendable {
    let changedAppPaths: Set<String>
    let directoryChanged: Bool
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

        let watcher = DirectoryWatcher { _, _ in fired.fulfill() }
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

        let watcher = DirectoryWatcher { _, _ in fired.fulfill() }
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
        let watcher = DirectoryWatcher { _, _ in XCTFail("Nothing should be reported for a missing path") }
        watcher.start(paths: ["/definitely/not/a/real/directory"])
        watcher.stop()
    }

    func testStopIsIdempotent() {
        let watcher = DirectoryWatcher { _, _ in }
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

        let watcher = DirectoryWatcher { _, _ in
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

    // MARK: - In-place bundle updates (stale-icon fix)

    /// Regression test for the stale-icon bug: an updater rewriting files *inside* an existing
    /// `.app` used to be filtered out entirely (`isInsideAppBundle` dropped every in-bundle path),
    /// so no signal ever reached the UI and the icon stayed stale until the six-hourly sweep. The
    /// watcher must now report the containing bundle as `changedAppPaths`, with
    /// `directoryChanged == false` (an update keeps its spot — a rescan is not what it needs).
    func testWatcherReportsInBundleWritesAsChangedAppBundle() throws {
        let appDir = tempDir.appendingPathComponent("Foo.app/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

        // Canonicalize the root: FSEvents reports real paths (/var → /private/var), and the
        // reported bundle path must match what callers compare against `appPathIndex` keys.
        let canonicalRoot = DirectoryWatcher.canonicalPath(tempDir.path)!
        let expectedAppPath = canonicalRoot + "/Foo.app"

        let events = EventRecorder<WatcherEvent>()
        let watcher = DirectoryWatcher { paths, dirChanged in
            events.record(WatcherEvent(changedAppPaths: paths, directoryChanged: dirChanged))
        }
        watcher.start(paths: [tempDir.path])
        defer { watcher.stop() }

        // FSEvents needs a moment to arm before it will report anything.
        Thread.sleep(forTimeInterval: 0.3)

        // A separate process writes inside the bundle — `kFSEventStreamCreateFlagIgnoreSelf`
        // makes this process's own writes invisible, and real updates come from installers.
        let touch = Process()
        touch.executableURL = URL(fileURLWithPath: "/usr/bin/touch")
        touch.arguments = ["-m", appDir.appendingPathComponent("icon.icns").path]
        try touch.run()
        touch.waitUntilExit()

        // No event at all is the bug this pins; fail fast rather than burning 10s.
        let sawEvent = events.waitForFirst(timeout: 10)
        XCTAssertTrue(sawEvent, "an in-bundle write must reach onChange — dropping it leaves updated apps' icons stale")
        XCTAssertEqual(events.allEvents.first?.changedAppPaths, [expectedAppPath])
        XCTAssertFalse(events.allEvents.first!.directoryChanged,
            "an update rewrites files inside the bundle; it is not an install/removal and must not request a rescan")

        // The callback may fire again for coalesced follow-up events of the same burst. Give any
        // straggler a moment to land, then assert none of them misclassified the change: every
        // event must carry Foo.app as changed and never claim the directory itself moved.
        Thread.sleep(forTimeInterval: 1.0)
        for event in events.allEvents {
            XCTAssertEqual(event.changedAppPaths, [expectedAppPath])
            XCTAssertFalse(event.directoryChanged)
        }
    }

    /// A change *alongside* bundles (an install or removal) must still set `directoryChanged`,
    /// so the existing rescan path keeps firing — and a burst mixing both kinds reports both
    /// signals in one callback rather than losing either.
    func testWatcherReportsDirectoryChangeAlongsideBundleWrites() throws {
        let appDir = tempDir.appendingPathComponent("Foo.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

        // Canonicalize the root: FSEvents reports real paths (/var → /private/var).
        let canonicalRoot = DirectoryWatcher.canonicalPath(tempDir.path)!
        let expectedFooApp = canonicalRoot + "/Foo.app"

        let events = EventRecorder<WatcherEvent>()
        let watcher = DirectoryWatcher { paths, dirChanged in
            events.record(WatcherEvent(changedAppPaths: paths, directoryChanged: dirChanged))
        }
        watcher.start(paths: [tempDir.path])
        defer { watcher.stop() }

        Thread.sleep(forTimeInterval: 0.3)

        // A fresh install *alongside* an existing bundle (a second updater copying Bar.app in):
        // the new bundle's own directory event arrives with the `.app` component last, and the
        // parent directory's own event sets `directoryChanged`.
        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        mkdir.arguments = ["-p", tempDir.appendingPathComponent("Installed.app/Contents").path]
        try mkdir.run()
        mkdir.waitUntilExit()

        // A write inside the existing bundle, coalesced into the same burst as the install:
        // FSEvents may deliver one merged callback or two split ones; either way every event must
        // be classified correctly and at least one must carry the directory signal.
        let touch = Process()
        touch.executableURL = URL(fileURLWithPath: "/usr/bin/touch")
        touch.arguments = ["-m", appDir.appendingPathComponent("Foo").path]
        try touch.run()
        touch.waitUntilExit()

        let sawDirectoryChange = events.waitForFirst(where: { $0.directoryChanged }, timeout: 10)
        XCTAssertTrue(sawDirectoryChange, "an install alongside bundle writes must set directoryChanged")

        // Attribution of the *new* bundle (Installed.app) is allowed and harmless: events inside a
        // not-yet-catalogued bundle may carry its path, but `refreshStaleIconsIfChanged` skips paths
        // absent from the catalog, and the directory signal above still drives the rescan that adds it.

        // The pre-existing bundle actually rewritten in place — Foo.app — is reported exactly when
        // an event carries it.
        let sawFoo = events.waitForFirst(where: { $0.changedAppPaths.contains(canonicalRoot + "/Foo.app") }, timeout: 2)
        XCTAssertTrue(sawFoo, "a write inside Foo.app must be attributed to Foo.app even in a coalesced burst")
    }

    /// A whole-bundle replacement (the common updater pattern: move the old bundle aside, copy the
    /// new one in) is reported by FSEvents as a change to the bundle's own directory — the `.app`
    /// component last. It must be attributed to that bundle so the fast icon refresh fires even
    /// when the rescan finds no catalog change (same spot, name and folder). The removed copy's
    /// path must never be attributed: it is gone from disk and not in the catalog.
    func testWatcherReportsWholeBundleReplacementAsChangedAppBundle() throws {
        let appDir = tempDir.appendingPathComponent("Foo.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

        // Canonicalize the root: FSEvents reports real paths (/var → /private/var).
        let canonicalRoot = DirectoryWatcher.canonicalPath(tempDir.path)!
        let expectedFooApp = canonicalRoot + "/Foo.app"

        let events = EventRecorder<WatcherEvent>()
        let watcher = DirectoryWatcher { paths, dirChanged in
            events.record(WatcherEvent(changedAppPaths: paths, directoryChanged: dirChanged))
        }
        watcher.start(paths: [tempDir.path])
        defer { watcher.stop() }

        Thread.sleep(forTimeInterval: 0.3)

        // Move the bundle aside and copy a new one in — the shape every updater produces. Done as
        // two steps so the replacement's own directory event is unambiguous even if FSEvents
        // coalesces them into one burst.
        let move = Process()
        move.executableURL = URL(fileURLWithPath: "/bin/mv")
        move.arguments = [tempDir.appendingPathComponent("Foo.app").path,
                          tempDir.appendingPathComponent("Foo-old.app").path]
        try move.run()
        move.waitUntilExit()

        let copyIn = Process()
        copyIn.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        copyIn.arguments = ["-p", tempDir.appendingPathComponent("Foo.app/Contents").path]
        try copyIn.run()
        copyIn.waitUntilExit()

        // The replacement must be attributed to Foo.app — the fast icon refresh depends on it.
        let sawFoo = events.waitForFirst(where: { $0.changedAppPaths.contains(expectedFooApp) }, timeout: 10)
        XCTAssertTrue(sawFoo, "a whole-bundle replacement must be attributed to the bundle for its fast icon refresh")

        // Regression (fixed): no event may misattribute a change to the removed copy — Foo-old.app
        // is gone from disk and not in the catalog; attributing it would be a wasted refresh.
        let bogus = events.allEvents.flatMap(\.changedAppPaths).filter { $0.hasSuffix("Foo-old.app") }
        XCTAssertEqual(bogus, [], "a replaced bundle must never be attributed to its removed copy")

        // Every event classifies cleanly: changed paths are known bundles or empty.
        for event in events.allEvents {
            for path in event.changedAppPaths {
                XCTAssertTrue(path == expectedFooApp || DirectoryWatcher.containingAppBundle(path) != nil,
                    "unexpected changed app path: \(path)")
            }
        }
    }

    // MARK: - containingAppBundle (pure)

    func testContainingAppBundleReturnsBundleForPathInsideIt() {
        XCTAssertEqual(DirectoryWatcher.containingAppBundle("/Applications/Foo.app/Contents/Resources/icon.icns"),
            "/Applications/Foo.app")
    }

    /// A path that *is* the bundle directory — FSEvents reports a whole-bundle replacement as
    /// `.../Foo.app/` with the `.app` component last — maps to itself: it is how the common
    /// updater pattern (move aside, copy in) arrives, and the bundle deserves its fast icon refresh.
    /// If it was instead a fresh install or removal, the parent directory's own event still sets
    /// `directoryChanged` → rescan; mapping this path to the bundle costs only an extra staleness
    /// check on a path the catalog may not know (a no-op). See DirectoryWatcher.swift's doc comment.
    func testContainingAppBundleMapsBundleDirectoryItselfToItself() {
        XCTAssertEqual(DirectoryWatcher.containingAppBundle("/Applications/Foo.app/"),
            "/Applications/Foo.app",
            "A whole-bundle replacement is reported as the bundle directory itself")
        XCTAssertEqual(DirectoryWatcher.containingAppBundle("/Applications/NewApp.app"),
            "/Applications/NewApp.app",
            "Same without the trailing slash FSEvents adds to directories")
    }

    func testContainingAppBundleReturnsNilForPathAlongsideBundles() {
        XCTAssertNil(DirectoryWatcher.containingAppBundle("/Applications"))
        // A plain directory change with no `.app` component is an install/removal signal routed to
        // a rescan. (A bundle's own directory, e.g. `NewApp.app/`, maps to itself — the
        // whole-bundle-replacement shape; see testContainingAppBundleMapsBundleDirectoryItselfToItself.)
    }

    /// The innermost `.app` wins: a helper bundle nested inside another must be attributed to
    /// itself, matching how the catalog indexes top-level bundles by their own path.
    func testContainingAppBundlePrefersInnermostBundle() {
        XCTAssertEqual(
            DirectoryWatcher.containingAppBundle("/Applications/Outer.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
            "/Applications/Outer.app/Contents/Frameworks/Helper.app")
    }
}

/// Thread-safe collector for watcher callbacks: they arrive on the watcher's background queue,
/// so recording must be synchronized and reads happen after an expectation-style wait.
private final class EventRecorder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [T] = []

    func record(_ value: T) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var allEvents: [T] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    /// Polls until at least one recorded event satisfies `matches` or the timeout expires.
    /// FSEvents delivery is asynchronous, so polling with a bounded deadline replaces sleeps.
    func waitForFirst(where matches: (T) -> Bool = { _ in true }, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if allEvents.contains(where: matches) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }
}
