import XCTest
@testable import MacMuster

/// Covers `LibraryScanState.allScanDirectories`'s `didSet`: it must not invalidate every display
/// cache on a redundant assignment, and a real add/remove of a custom directory must rescan right
/// away rather than waiting out the 1s FSEvents settle delay meant for filesystem churn.
@MainActor
final class LibraryScanStateDirectoryChangeTests: XCTestCase {

    private var library: LibraryScanState!

    override func setUp() async throws {
        clearAllUserDefaultsState()
        library = LibraryScanState()
    }

    override func tearDown() async throws {
        clearAllUserDefaultsState()
        library.cleanupTimerAndObservers()
        library = nil
    }

    /// A real, owned, non-symlinked directory under the system temp dir — `isValidCustomDirectory`
    /// rejects symlinks, and the raw temp path resolves through one on macOS (`/var` → `/private/var`).
    private func makeTestDirectory() -> String {
        let tempRoot = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
        let testDir = (tempRoot as NSString).appendingPathComponent("MacMusterDirChangeTest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: testDir, withIntermediateDirectories: true)
        return testDir
    }

    /// A minimal but valid `.app` bundle: `ApplicationScanner` requires a `Contents` subdirectory
    /// or it treats the bundle as broken and skips it.
    private func makeAppBundle(named name: String, in directory: String) throws -> String {
        let bundlePath = (directory as NSString).appendingPathComponent(name)
        try FileManager.default.createDirectory(
            atPath: (bundlePath as NSString).appendingPathComponent("Contents"),
            withIntermediateDirectories: true
        )
        return bundlePath
    }

    private func makeApp(_ path: String, isFolder: Bool = false) -> Application {
        Application(id: path, name: (path as NSString).lastPathComponent, path: path,
                    installationDate: Date(timeIntervalSince1970: 0), isFolder: isFolder)
    }

    private func pollUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - Redundant assignments must not invalidate caches

    func testReassigningAllScanDirectoriesToTheSameValueDoesNotBumpDataVersion() {
        library.isLoading = false
        let unchanged = library.allScanDirectories
        let versionBefore = library.dataVersion

        library.allScanDirectories = unchanged

        XCTAssertEqual(library.dataVersion, versionBefore,
            "Assigning the same directory list must not invalidate every display cache")
    }

    func testAssigningTheSameCustomDirectoriesDoesNotBumpDataVersion() async throws {
        library.isLoading = false
        let testDir = makeTestDirectory()
        defer { try? FileManager.default.removeItem(atPath: testDir) }
        let appBundle = try makeAppBundle(named: "PollTester.app", in: testDir)

        library.customDirectories = [testDir]
        let scanned = await pollUntil(timeout: 1.5) {
            self.library.displayOrder.contains { $0.path == appBundle }
        }
        XCTAssertTrue(scanned, "setup: the directory change should have scanned before testing the redundant re-set")

        let versionBefore = library.dataVersion
        library.customDirectories = [testDir]

        XCTAssertEqual(library.dataVersion, versionBefore,
            "Re-saving the same custom directories (e.g. reopening Settings) must not invalidate every display cache")
    }

    // MARK: - A real change rescans immediately, not after the FSEvents settle delay

    func testAddingACustomDirectoryScansWithoutWaitingForTheFileSystemSettleDelay() async throws {
        library.isLoading = false
        // A settle delay far longer than the poll budget below: a rescan gated on it cannot finish
        // in time, while an immediate rescan finishes in milliseconds, so the budget fails only on the bug.
        library.fileSystemSettleDelay = 60_000_000_000
        let testDir = makeTestDirectory()
        defer { try? FileManager.default.removeItem(atPath: testDir) }
        let appBundle = try makeAppBundle(named: "NewlyAdded.app", in: testDir)

        library.addCustomDirectory(testDir)

        // A directory add/remove is a user action, not FSEvents churn, so it must not be gated behind the settle delay.
        let found = await pollUntil(timeout: 5) {
            self.library.displayOrder.contains { $0.path == appBundle }
        }
        XCTAssertTrue(found,
            "Adding a custom directory should rescan immediately, not wait out the 1s FSEvents settle delay")
    }

    func testRemovingACustomDirectoryRescansWithoutWaitingForTheFileSystemSettleDelay() async throws {
        library.isLoading = false
        // See the add test: the settle delay is far longer than the poll budget, so only a
        // settle-gated rescan could miss the window.
        library.fileSystemSettleDelay = 60_000_000_000
        let testDir = makeTestDirectory()
        defer { try? FileManager.default.removeItem(atPath: testDir) }
        let appBundle = try makeAppBundle(named: "ToBeRemoved.app", in: testDir)

        library.addCustomDirectory(testDir)
        let added = await pollUntil(timeout: 5) {
            self.library.displayOrder.contains { $0.path == appBundle }
        }
        XCTAssertTrue(added, "setup: the app should be visible before testing its removal")

        library.removeCustomDirectory(testDir)

        let removed = await pollUntil(timeout: 5) {
            !self.library.displayOrder.contains { $0.path == appBundle }
        }
        XCTAssertTrue(removed,
            "Removing a custom directory should rescan immediately, not wait out the FSEvents settle delay")
    }

    // MARK: - A watcher event must not delay a queued immediate rescan

    /// A user-requested directory add queues an immediate rescan. A watcher event arriving while
    /// it waits must not cancel it and requeue behind the settle delay; it is kept for a follow-up
    /// instead (`pendingRescanAfterCurrent`). Driven end to end: a scan "in progress" holds the
    /// immediate rescan in its wait loop, another process installs a bundle so the real watcher
    /// fires, then the scan is released. With a 60 s settle delay, the app shows up within the
    /// poll budget only if the immediate rescan survived the event.
    func testWatcherEventDuringAQueuedImmediateRescanDoesNotDelayIt() async throws {
        library.isLoading = false
        library.fileSystemSettleDelay = 60_000_000_000
        let testDir = makeTestDirectory()
        defer { try? FileManager.default.removeItem(atPath: testDir) }
        let existing = try makeAppBundle(named: "AlreadyThere.app", in: testDir)

        library.isScanning = true
        library.addCustomDirectory(testDir)

        // Let the watcher arm, then install from another process: the stream ignores this
        // process's own writes (`kFSEventStreamCreateFlagIgnoreSelf`).
        try await Task.sleep(nanoseconds: 300_000_000)
        let mkdir = Process()
        mkdir.executableURL = URL(fileURLWithPath: "/bin/mkdir")
        mkdir.arguments = ["-p", (testDir as NSString).appendingPathComponent("JustInstalled.app/Contents")]
        try mkdir.run()
        mkdir.waitUntilExit()
        // No observable signal for "the event reached the library" without a new seam; FSEvents
        // delivers the first event of a quiet period at once (NoDefer), so a second is ample.
        try await Task.sleep(nanoseconds: 1_000_000_000)

        library.isScanning = false

        let found = await pollUntil(timeout: 5) {
            self.library.displayOrder.contains { $0.path == existing }
        }
        XCTAssertTrue(found,
            "A watcher event must not push a queued immediate rescan behind the FSEvents settle delay")
    }

    // MARK: - Bundle identity baseline

    /// The inode baseline is what lets a directory event refresh only the bundle that was
    /// replaced. Folder tiles have no bundle and a vanished path has no inode; neither may get
    /// an entry (a stale one would read as "unchanged" forever).
    func testBundleFileNumbersCoverOnlyBundlesThatExist() throws {
        let testDir = makeTestDirectory()
        defer { try? FileManager.default.removeItem(atPath: testDir) }
        let present = try makeAppBundle(named: "Present.app", in: testDir)
        let gone = (testDir as NSString).appendingPathComponent("Gone.app")
        // A folder tile whose `path` happens to exist on disk, so only the `isFolder` guard can
        // keep it out (real tiles carry a UUID, which would be skipped as missing anyway).
        let numbers = LibraryScanState.readBundleFileNumbers(of: [
            makeApp(present), makeApp(gone), makeApp(testDir, isFolder: true),
        ])

        XCTAssertEqual(Array(numbers.keys), [present])
    }

    /// Replacing a bundle (how installers and app updaters swap in a new version) gives it a new
    /// inode; writing inside it does not. That difference is the whole narrowing signal.
    func testBundleFileNumberChangesWhenTheBundleIsReplacedNotWhenItsContentsChange() throws {
        let testDir = makeTestDirectory()
        defer { try? FileManager.default.removeItem(atPath: testDir) }
        let path = try makeAppBundle(named: "Updated.app", in: testDir)
        let app = makeApp(path)
        let original = try XCTUnwrap(LibraryScanState.readBundleFileNumbers(of: [app])[path])

        try Data("x".utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist"))
        XCTAssertEqual(LibraryScanState.readBundleFileNumbers(of: [app])[path], original,
            "An in-place write is handled by the bundle-change path, not the inode baseline")

        // Create the replacement before removing the original, so the filesystem cannot hand the
        // freed inode straight back.
        let staged = try makeAppBundle(named: "Updated-staged.app", in: testDir)
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.moveItem(atPath: staged, toPath: path)
        XCTAssertNotEqual(LibraryScanState.readBundleFileNumbers(of: [app])[path], original)
    }
}
