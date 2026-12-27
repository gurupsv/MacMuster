import XCTest

/// Keeps new code from raising system UI behind `SystemUIGuard`'s back. The guard itself traps,
/// so it cannot be exercised here; this reads `Sources/` instead.
final class SystemUIGuardTests: XCTestCase {

    /// Calls that raise something a human has to dismiss, or launch a real app.
    private let blockingCalls = ["runModal()", "beginSheetModal", ".begin {", ".openApplication("]

    /// How many lines above a call may hold its guard.
    private let guardReach = 6

    func testEveryBlockingCallIsBehindSystemUIGuard() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var guardedCalls = 0

        for case let file as URL in files where file.pathExtension == "swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (index, line) in lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                // `RestorePreviewPanel.runModal` is async and suspends rather than blocking.
                guard !code.hasPrefix("//"), !code.contains("func runModal"),
                      !code.contains("await previewPanel.runModal()"),
                      blockingCalls.contains(where: code.contains) else { continue }
                let preceding = lines[max(0, index - guardReach)...index].joined(separator: "\n")
                XCTAssertTrue(preceding.contains("SystemUIGuard.allows("),
                    "\(file.lastPathComponent):\(index + 1) can block a test run. Put it behind "
                        + "SystemUIGuard.allows, or use AlertPresenter / ApplicationService.opener")
                guardedCalls += 1
            }
        }
        XCTAssertGreaterThan(guardedCalls, 0, "The scan found nothing — the patterns or path are stale")
    }
}
