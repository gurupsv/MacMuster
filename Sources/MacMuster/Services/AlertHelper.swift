import AppKit

/// Seam between "something wants to tell the user" and the modal `NSAlert` that does it.
/// `runModal()` blocks the main thread until a human clicks OK, which hangs `swift test`, so tests
/// swap `AlertPresenter.handler` for a recorder and assert on what was requested instead.
@MainActor
enum AlertPresenter {
    enum Style: Equatable { case info, error }

    struct Request: Equatable {
        let style: Style
        let title: String
        let message: String
    }

    /// Production handler: a blocking modal alert with a single OK button.
    static let modalHandler: (Request) -> Void = { request in
        let alert = NSAlert()
        alert.messageText = request.title
        alert.informativeText = request.message
        alert.alertStyle = request.style == .error ? .critical : .informational
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    /// Replaceable in tests only. Restore with `AlertPresenter.handler = AlertPresenter.modalHandler`.
    static var handler: (Request) -> Void = modalHandler
}

extension NSAlert {
    @MainActor
    static func showError(_ title: String, _ message: String) {
        AlertPresenter.handler(.init(style: .error, title: title, message: message))
    }

    @MainActor
    static func showInfo(_ title: String, _ message: String) {
        AlertPresenter.handler(.init(style: .info, title: title, message: message))
    }
}
