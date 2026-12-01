import XCTest
@testable import MacMuster

final class LocalizationTests: XCTestCase {

    func testLocalizedStringReturnsEnglishForBaseLanguage() {
        let result = String(localized: "OK")
        XCTAssertEqual(result, "OK", "Base localization should return the English string as-is")
    }

    func testLocalizedStringWithInterpolation() {
        let result = String(localized: "Could not launch \("TestApp").")
        XCTAssertTrue(result.contains("TestApp"), "Interpolated localized string should include the value")
    }

    func testAllCategoryRawValuesAreLocalizable() {
        for category in AppCategory.allCases {
            let localized = String(localized: String.LocalizationValue(category.rawValue))
            XCTAssertFalse(localized.isEmpty, "Category '\(category.rawValue)' should have a localizable entry")
        }
    }

    func testAllSortOptionRawValuesAreLocalizable() {
        for option in ApplicationSorter.SortOption.allCases {
            let localized = String(localized: String.LocalizationValue(option.rawValue))
            XCTAssertFalse(localized.isEmpty, "Sort option '\(option.rawValue)' should have a localizable entry")
        }
    }

    func testAllIconSizeRawValuesAreLocalizable() {
        for size in IconSize.allCases {
            let localized = String(localized: String.LocalizationValue(size.rawValue))
            XCTAssertFalse(localized.isEmpty, "Icon size '\(size.rawValue)' should have a localizable entry")
        }
    }

    func testAllLaunchModeRawValuesAreLocalizable() {
        for mode in LaunchMode.allCases {
            let localized = String(localized: String.LocalizationValue(mode.rawValue))
            XCTAssertFalse(localized.isEmpty, "Launch mode '\(mode.rawValue)' should have a localizable entry")
        }
    }

    @MainActor
    func testAlertHelperUsesLocalizedOKButton() {
        let alert = NSAlert()
        alert.addButton(withTitle: String(localized: "OK"))
        XCTAssertEqual(alert.buttons.first?.title, "OK", "Alert OK button should use localized string")
    }

    // MARK: - Catalog coverage

    /// Every plain (non-interpolated) UI string literal in `Sources/` must be a key in
    /// `Localizable.xcstrings`. `String(localized:)` silently falls back to its key, so the tests
    /// above can never fail on a missing entry; this one reads the sources and the catalog directly.
    /// Interpolated literals are skipped (their catalog keys use format placeholders), as are
    /// strings the code matches on and so must not change.
    func testUserVisibleLiteralsAreInCatalog() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
        let sourcesDir = repoRoot.appendingPathComponent("Sources/MacMuster")
        let catalogURL = sourcesDir.appendingPathComponent("Resources/Localizable.xcstrings")
        guard let catalogData = try? Data(contentsOf: catalogURL),
              let catalog = try JSONSerialization.jsonObject(with: catalogData) as? [String: Any],
              let strings = catalog["strings"] as? [String: Any] else {
            throw XCTSkip("Localizable.xcstrings not found next to the test sources")
        }
        let keys = Set(strings.keys)

        // Call sites whose first string argument is shown to the user.
        let pattern = #"(?:\bText|\bButton|\bToggle|\bLabel|\bPicker|\bTextField|\bSecureField|\bSection|\.help|\.accessibilityLabel|\.navigationTitle|String\(localized:|withTitle:|messageText\s*=|informativeText\s*=)\s*\(?\s*"((?:[^"\\]|\\.)*)""#
        let regex = try NSRegularExpression(pattern: pattern)
        let notUserVisible: Set<String> = []

        var missing = Set<String>()
        let enumerator = FileManager.default.enumerator(at: sourcesDir, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "swift",
                  let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                guard let r = Range(match.range(at: 1), in: text) else { continue }
                let raw = String(text[r])
                if raw.isEmpty || raw.contains("\\(") { continue }
                let key = raw.replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\\"", with: "\"")
                if !keys.contains(key) && !notUserVisible.contains(key) {
                    missing.insert("\(key)  [\(url.lastPathComponent)]")
                }
            }
        }
        XCTAssertTrue(missing.isEmpty,
                      "Add these to Localizable.xcstrings:\n" + missing.sorted().joined(separator: "\n"))
    }
}
