import AppKit

/// The single place a modal alert is actually raised.
///
/// `NSAlert.runModal()` blocks until a human clicks, so a test that reaches it hangs `swift test`
/// (or, worse, sits behind a popup while the run reports green). Everything that shows an alert
/// goes through `handler`; tests swap it for a recorder and restore `defaultHandler` in
/// `defer`/`tearDown`. See `docs/AGENTS-tests.md`.
@MainActor
enum AlertPresenter {
    struct Request: Equatable, Sendable {
        enum Style: Equatable, Sendable { case critical, informational }
        var title: String
        var message: String
        var style: Style
        /// Button titles in display order. The first is the default button.
        var buttons: [String]
    }

    /// Presents the request and returns the zero-based index of the button chosen.
    typealias Handler = @MainActor (Request) -> Int

    /// Production behaviour: a real modal `NSAlert`.
    static let defaultHandler: Handler = { request in
        // The last button is the dismissive one ("Later"); a lone "OK" is index 0.
        guard SystemUIGuard.allows("alert '\(request.title)'") else { return request.buttons.count - 1 }
        let alert = NSAlert()
        alert.messageText = request.title
        alert.informativeText = request.message
        alert.alertStyle = request.style == .critical ? .critical : .informational
        for title in request.buttons { alert.addButton(withTitle: title) }
        let response = alert.runModal()
        return max(0, response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
    }

    /// Replaceable by tests only; production code never assigns it.
    static var handler: Handler = defaultHandler

    @discardableResult
    static func present(_ request: Request) -> Int { handler(request) }
}

extension NSAlert {
    static func showError(_ title: String, _ message: String) {
        AlertPresenter.present(.init(title: title, message: message, style: .critical,
                                     buttons: [String(localized: "OK")]))
    }

    static func showInfo(_ title: String, _ message: String) {
        AlertPresenter.present(.init(title: title, message: message, style: .informational,
                                     buttons: [String(localized: "OK")]))
    }
}
