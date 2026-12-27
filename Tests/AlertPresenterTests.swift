import XCTest
@testable import MacMuster

/// The alert seam: code that would block on a modal `NSAlert` must be observable without one.
@MainActor
final class AlertPresenterTests: XCTestCase {

    override func tearDown() async throws {
        AlertPresenter.handler = AlertPresenter.defaultHandler
    }

    /// Installs a recorder that answers `answer` and returns the requests it saw.
    private func record(answering answer: Int = 0) -> () -> [AlertPresenter.Request] {
        var seen: [AlertPresenter.Request] = []
        AlertPresenter.handler = { request in
            seen.append(request)
            return answer
        }
        return { seen }
    }

    func testShowErrorIsRoutedThroughTheHandlerAsACriticalAlert() {
        let requests = record()
        NSAlert.showError("Launch Failed", "Could not launch Foo.")
        XCTAssertEqual(requests(), [.init(title: "Launch Failed", message: "Could not launch Foo.",
                                          style: .critical, buttons: [String(localized: "OK")])])
    }

    func testShowInfoIsRoutedThroughTheHandlerAsAnInformationalAlert() {
        let requests = record()
        NSAlert.showInfo("Export Complete", "Saved.")
        XCTAssertEqual(requests(), [.init(title: "Export Complete", message: "Saved.",
                                          style: .informational, buttons: [String(localized: "OK")])])
    }

    func testPresentReturnsTheChosenButtonIndex() {
        _ = record(answering: 1)
        let choice = AlertPresenter.present(.init(title: "t", message: "m", style: .informational,
                                                  buttons: ["View Release", "Later"]))
        XCTAssertEqual(choice, 1)
    }
}
