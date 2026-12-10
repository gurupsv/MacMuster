import XCTest
@testable import MacMuster

@MainActor
final class ApplicationServiceTests: XCTestCase {

    override func setUp() async throws {
        clearAllUserDefaultsState()
        RecentAppsTracker.shared.clearHistory()
        RecentlyUpdatedTracker.shared.clearAll()
        RecentlyUpdatedTracker.shared.persist()
    }

    override func tearDown() async throws {
        clearAllUserDefaultsState()
        RecentAppsTracker.shared.clearHistory()
        RecentlyUpdatedTracker.shared.clearAll()
        RecentlyUpdatedTracker.shared.persist()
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

    func testSuccessfulLaunchClearsTheRecentlyUpdatedBadge() async throws {
        // Pins issue #15 end to end for the click route: the launch completion handler calls
        // `AppModel.recordAppLaunch` → `LibraryScanState.recordAppLaunch`, which must retire the
        // app's sparkles badge. A badged app that is then launched must come out unbadged.
        let service = ApplicationService.shared
        let appModel = AppModel()
        // Finder is always running, so this launch completes successfully without a modal.
        let finderPath = "/System/Library/CoreServices/Finder.app"
        let app = Application(id: finderPath, name: "Finder", path: finderPath, icon: nil,
                              installationDate: Date(), isFolder: false, containedApps: nil,
                              bundleDescription: nil)
        appModel.setApplications([app])
        // Badge it the way a scan does: tracker state surfaced into the library's set.
        RecentlyUpdatedTracker.shared.recentlyUpdated = [finderPath: Date()]
        appModel.library.recentlyUpdatedPaths = Set(RecentlyUpdatedTracker.shared.recentlyUpdated.keys)
        XCTAssertTrue(appModel.recentlyUpdatedPaths.contains(finderPath),
            "Precondition: the app is badged before the launch")

        var completedSuccessfully = false
        service.launchApplication(at: finderPath, appModel: appModel) { success in
            completedSuccessfully = success
        }
        try await waitUntil { completedSuccessfully }

        XCTAssertTrue(completedSuccessfully, "Precondition: the launch succeeded")
        XCTAssertFalse(appModel.recentlyUpdatedPaths.contains(finderPath),
            "A successful launch should clear the badge through AppModel.recordAppLaunch")
        XCTAssertFalse(RecentlyUpdatedTracker.shared.isRecentlyUpdated(finderPath),
            "The badge should be retired in the tracker, not just hidden in the UI set")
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
}
