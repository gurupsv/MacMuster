import AppKit

@MainActor
class ApplicationService {
    static let shared = ApplicationService()

    private init() {}

    /// The call that actually asks LaunchServices to open a bundle. Replaceable in tests only:
    /// a bundle that passes `fileExists` but is not a real app (an empty `Foo.app` directory) makes
    /// LaunchServices show its own "File Not Found"/"can't be opened" system alert, which no test
    /// can dismiss. Restore with `ApplicationService.shared.opener = ApplicationService.workspaceOpener`.
    nonisolated static let workspaceOpener: @Sendable (URL, @escaping @Sendable (NSRunningApplication?, Error?) -> Void) -> Void = { url, completion in
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: completion)
    }

    var opener: @Sendable (URL, @escaping @Sendable (NSRunningApplication?, Error?) -> Void) -> Void = ApplicationService.workspaceOpener

    /// Launches an application asynchronously via NSWorkspace.openApplication.
    ///
    /// This is the non-blocking variant: the synchronous `NSWorkspace.open(_:)` blocked the
    /// main thread for 283–963 ms depending on app weight. `openApplication` returns in <1 ms
    /// and reports the result on a completion handler, keeping the UI responsive.
    ///
    /// Launch recording happens exactly once, inside the completion handler, so `updateFilteredApps()`
    /// does not run on the click's critical path.
    ///
    /// - Parameters:
    ///   - path: full path to the `.app` bundle
    ///   - appModel: if provided, records the launch in completion handler
    ///   - onComplete: called on the main actor when LaunchServices returns, with `true` if successful
    func launchApplication(at path: String, appModel: AppModel? = nil, onComplete: @escaping @MainActor (Bool) -> Void = { _ in }) {
        // LaunchServices reports a missing bundle through the completion handler *and* puts up its own
        // "application can't be opened" alert. An app uninstalled since the last scan would show that
        // alert to the user, and the unit tests that launch nonexistent paths showed one per test run.
        // A single `stat` on the bundle path avoids both.
        guard FileManager.default.fileExists(atPath: path) else {
            Task { @MainActor in onComplete(false) }
            return
        }

        opener(URL(fileURLWithPath: path)) { runningApp, error in
            Task { @MainActor in
                // Un-minimize if the app was running but hidden (see F-11)
                if let runningApp, runningApp.isHidden {
                    runningApp.unhide()
                }

                let success = error == nil
                if success {
                    appModel?.recordAppLaunch(at: path)
                }
                onComplete(success)
            }
        }
    }
}
