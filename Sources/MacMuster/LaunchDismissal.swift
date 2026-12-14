import AppKit

/// How the launcher dismisses itself after a click-launch: how long the feedback beat lasts, how
/// the delayed hide is scheduled, and what the hide does.
///
/// Lives outside `AppModel` because `AppModel` is a facade that must not grow (Issue #5). These
/// are replaceable so a test can drive `AppModel.launchAndDismiss` without sleeping through the
/// real feedback beat or hiding a window. Production code never assigns them; a test that does
/// must restore the `default…` value in `defer`/`tearDown`.
@MainActor
enum LaunchDismissal {
    typealias Duration = @MainActor (_ reduceMotion: Bool) -> UInt64
    typealias Scheduler = @MainActor (UInt64, @escaping @MainActor () -> Void) -> Task<Void, Never>
    typealias Dismiss = @MainActor () -> Void

    /// No feedback beat under Reduce Motion: the beat exists only to show the launch animation.
    static let defaultDuration: Duration = { reduceMotion in
        reduceMotion ? 0 : LaunchMetrics.dismissFeedbackNanoseconds
    }

    /// Runs `action` after `duration`, unless the returned task is cancelled first (a launch that
    /// fails fast cancels it so the launcher does not flicker shut and back open).
    static let defaultScheduler: Scheduler = { duration, action in
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: duration)
            guard !Task.isCancelled else { return }
            action()
        }
    }

    static let defaultDismiss: Dismiss = { StatusBarManager.shared.hideWindow() }

    static var duration: Duration = defaultDuration
    static var schedule: Scheduler = defaultScheduler
    static var dismiss: Dismiss = defaultDismiss
}
