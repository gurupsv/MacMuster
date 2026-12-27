import Foundation

/// Stops a test run at the moment it would raise system UI that only a human can dismiss.
///
/// An unattended run (CI, a coding agent) hangs forever on a modal, with nothing saying why.
/// Replacing `AlertPresenter.handler` / `ApplicationService.opener` is still how a test drives
/// these branches; this is the backstop for the test that forgets. Debug builds only: a release
/// build always answers `true`.
enum SystemUIGuard {
    /// `false` must be treated as "the user cancelled". In a debug test run this traps first,
    /// so the message names the offending dialog instead of the run sitting behind it.
    static func allows(_ what: @autoclosure () -> String) -> Bool {
        #if DEBUG
        // XCTest is only ever loaded into a test process, never into the app.
        if NSClassFromString("XCTestCase") != nil {
            assertionFailure("System UI opened during a test: \(what()). Stub it — see docs/AGENTS-tests.md.")
            return false
        }
        #endif
        return true
    }
}
