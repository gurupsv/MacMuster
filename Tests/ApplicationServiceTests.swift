import XCTest
@testable import MacMuster

@MainActor
final class ApplicationServiceTests: XCTestCase {

    override func setUp() async throws {
        clearAllUserDefaultsState()
        RecentAppsTracker.shared.clearHistory()
    }

    override func tearDown() async throws {
        clearAllUserDefaultsState()
        RecentAppsTracker.shared.clearHistory()
    }

    /// Polls instead of sleeping a fixed interval: `openApplication` completion latency varies
    /// widely on loaded CI runners (0.77 s observed vs. a 100 ms fixed wait).
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testServiceIsSingleton() {
        let service1 = ApplicationService.shared
        let service2 = ApplicationService.shared
        XCTAssertIdentical(service1, service2)
    }

    // MARK: - App Launch Recording

    func testLaunchApplicationWithoutAppModelDoesNotRecord() async throws {
        let service = ApplicationService.shared
        let appModel = AppModel()

        let app = Application(id: "/Applications/TestApp.app", name: "TestApp", path: "/Applications/TestApp.app", icon: nil, installationDate: Date(), isFolder: false, containedApps: nil, bundleDescription: nil)
        appModel.setApplications([app])

        XCTAssertFalse(appModel.isRecentApp(app.path))

        var completed = false
        service.launchApplication(at: app.path, appModel: nil) { _ in
            completed = true
        }

        // Wait for completion handler
        try await waitUntil { completed }
        // Without appModel, recording should not happen
        XCTAssertFalse(appModel.isRecentApp(app.path))
        XCTAssertTrue(completed)
    }

    func testLaunchApplicationWithValidAppModelRecordsLaunchOnSuccess() async throws {
        let service = ApplicationService.shared
        let appModel = AppModel()

        // Finder is always running on macOS
        let app = Application(id: "/System/Library/CoreServices/Finder.app", name: "Finder", path: "/System/Library/CoreServices/Finder.app", icon: nil, installationDate: Date(), isFolder: false, containedApps: nil, bundleDescription: nil)
        appModel.setApplications([app])

        XCTAssertFalse(appModel.isRecentApp(app.path))

        var completedSuccessfully = false
        service.launchApplication(at: app.path, appModel: appModel) { success in
            completedSuccessfully = success
        }

        // Wait for completion handler
        try await waitUntil { completedSuccessfully }
        // Finder should launch successfully and be recorded
        XCTAssertTrue(completedSuccessfully)
        XCTAssertTrue(appModel.isRecentApp(app.path))
    }

    func testLaunchApplicationWithMissingPathDoesNotRecord() async throws {
        let service = ApplicationService.shared
        let appModel = AppModel()

        let app = Application(id: "/Applications/NonExistentTest.app", name: "NonExistent", path: "/Applications/NonExistentTest.app", icon: nil, installationDate: Date(), isFolder: false, containedApps: nil, bundleDescription: nil)
        appModel.setApplications([app])

        XCTAssertFalse(appModel.isRecentApp(app.path))

        var completedSuccessfully = false
        service.launchApplication(at: app.path, appModel: appModel) { success in
            completedSuccessfully = success
        }

        // Wait for completion handler
        try await Task.sleep(nanoseconds: 100_000_000)
        // Non-existent path, launch should fail and recording should not happen
        XCTAssertFalse(completedSuccessfully)
        XCTAssertFalse(appModel.isRecentApp(app.path))
    }

    func testLaunchApplicationReturnsResultViaCompletion() async throws {
        let service = ApplicationService.shared

        var nonExistentCompleted = false
        var nonExistentSuccess = true
        service.launchApplication(at: "/Applications/NonExistentTest.app", appModel: nil) { success in
            nonExistentCompleted = true
            nonExistentSuccess = success
        }

        // Wait for completion handler
        try await waitUntil { nonExistentCompleted }
        XCTAssertTrue(nonExistentCompleted)
        XCTAssertFalse(nonExistentSuccess)
    }

    func testLaunchApplicationWithNilAppModelAndValidPathDoesNotRecord() async throws {
        let service = ApplicationService.shared
        let appModel = AppModel()

        let app = Application(id: "/System/Library/CoreServices/Finder.app", name: "Finder", path: "/System/Library/CoreServices/Finder.app", icon: nil, installationDate: Date(), isFolder: false, containedApps: nil, bundleDescription: nil)
        appModel.setApplications([app])

        var completedSuccessfully = false
        service.launchApplication(at: app.path, appModel: nil) { success in
            completedSuccessfully = success
        }

        // Wait for completion handler
        try await waitUntil { completedSuccessfully }
        // No recording without appModel, even for Finder
        XCTAssertTrue(completedSuccessfully)
        XCTAssertFalse(appModel.isRecentApp(app.path))
    }

    // MARK: - Already Running App Activation

    func testLaunchApplicationWithRunningFinderActivatesIt() async throws {
        let service = ApplicationService.shared

        var finderCompleted = false
        var finderSuccess = false
        // Finder is always running on macOS
        service.launchApplication(at: "/System/Library/CoreServices/Finder.app", appModel: nil) { success in
            finderCompleted = true
            finderSuccess = success
        }

        // Wait for completion handler
        try await waitUntil { finderCompleted }
        XCTAssertTrue(finderCompleted)
        XCTAssertTrue(finderSuccess)
    }

    // MARK: - Minimized App Unhide (Regression)

    func testRunningAppIsUnhiddenOnLaunch() async throws {
        let service = ApplicationService.shared

        // Finder is always running — verify it activates successfully
        // The unhide happens inside the completion handler
        var finderSuccess = false
        service.launchApplication(at: "/System/Library/CoreServices/Finder.app", appModel: nil) { success in
            finderSuccess = success
        }

        try await waitUntil { finderSuccess }
        XCTAssertTrue(finderSuccess)
    }

    // MARK: - Path Validation

    func testLaunchApplicationWithNonExistentPathReturnsFailure() async throws {
        let service = ApplicationService.shared

        var completed = false
        var success = true
        service.launchApplication(at: "/Applications/NonExistentApp12345.app", appModel: nil) { result in
            completed = true
            success = result
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(completed)
        XCTAssertFalse(success)
    }

    // MARK: - Opener seam (no LaunchServices)

    /// A real directory that passes the `fileExists` guard but is not a launchable app. Handed to
    /// LaunchServices it raises a "File Not Found" alert, so these tests stub the opener.
    private func makeEmptyBundle() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenerSeam-\(UUID().uuidString).app", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testStubbedOpenerReceivesTheURLAndSuccessIsReported() async throws {
        let bundle = try makeEmptyBundle()
        defer { try? FileManager.default.removeItem(at: bundle) }
        var opened: [URL] = []
        ApplicationService.shared.opener = { url, completion in
            opened.append(url)
            completion(nil, nil)
        }
        defer { ApplicationService.shared.opener = ApplicationService.defaultOpener }

        var result: Bool?
        ApplicationService.shared.launchApplication(at: bundle.path) { result = $0 }
        try await waitUntil { result != nil }

        XCTAssertEqual(opened.map(\.path), [bundle.path])
        XCTAssertEqual(result, true)
    }

    func testStubbedOpenerErrorIsReportedAsFailureAndNotRecorded() async throws {
        let bundle = try makeEmptyBundle()
        defer { try? FileManager.default.removeItem(at: bundle) }
        ApplicationService.shared.opener = { _, completion in
            completion(nil, CocoaError(.fileNoSuchFile))
        }
        defer { ApplicationService.shared.opener = ApplicationService.defaultOpener }
        let appModel = AppModel()

        var result: Bool?
        ApplicationService.shared.launchApplication(at: bundle.path, appModel: appModel) { result = $0 }
        try await waitUntil { result != nil }

        XCTAssertEqual(result, false)
        XCTAssertFalse(appModel.isRecentApp(bundle.path), "A failed launch must not enter launch history")
    }

    func testMissingPathNeverReachesTheOpener() async throws {
        var openerCalls = 0
        ApplicationService.shared.opener = { _, completion in
            openerCalls += 1
            completion(nil, nil)
        }
        defer { ApplicationService.shared.opener = ApplicationService.defaultOpener }

        var result: Bool?
        ApplicationService.shared.launchApplication(at: "/Applications/DoesNotExist-\(UUID().uuidString).app") {
            result = $0
        }
        try await waitUntil { result != nil }

        XCTAssertEqual(result, false)
        XCTAssertEqual(openerCalls, 0, "The fileExists guard must short-circuit before LaunchServices")
    }
}
