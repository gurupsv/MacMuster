import XCTest
@testable import MacMuster

@MainActor
final class UpdateCheckerTests: XCTestCase {

    private let keys = ["updateCheckEnabled", "lastUpdateCheck", "availableUpdateVersion", "availableUpdateURL", "dismissedUpdateVersion"]
    override func setUp() async throws { for k in keys { UserDefaults.standard.removeObject(forKey: k) } }
    override func tearDown() async throws { for k in keys { UserDefaults.standard.removeObject(forKey: k) } }

    private func payload(tag: String, url: String) -> Data {
        Data(#"{"tag_name":"\#(tag)","html_url":"\#(url)"}"#.utf8)
    }

    // MARK: - Version comparison

    func testIsNewerComparesNumerically() {
        XCTAssertTrue(UpdateChecker.isNewer(latest: "1.0.13", than: "1.0.12"))
        XCTAssertTrue(UpdateChecker.isNewer(latest: "1.0.100", than: "1.0.12"))
        XCTAssertTrue(UpdateChecker.isNewer(latest: "v2.0", than: "1.9.9"))
    }

    func testIsNewerFalseWhenEqualOrOlder() {
        XCTAssertFalse(UpdateChecker.isNewer(latest: "1.0.12", than: "1.0.12"))
        XCTAssertFalse(UpdateChecker.isNewer(latest: "1.1", than: "1.1.0"))
        XCTAssertFalse(UpdateChecker.isNewer(latest: "1.0.11", than: "1.0.12"))
    }

    func testIsNewerFalseForMalformedVersions() {
        XCTAssertFalse(UpdateChecker.isNewer(latest: "1.0.13-beta", than: "1.0.12"))
        XCTAssertFalse(UpdateChecker.isNewer(latest: "", than: "1.0.12"))
        XCTAssertFalse(UpdateChecker.isNewer(latest: "9.9.9", than: "garbage"))
    }

    // MARK: - Payload parsing

    func testParseAcceptsProjectReleaseURL() {
        let release = UpdateChecker.parseLatestRelease(
            from: payload(tag: "v1.0.13", url: "https://github.com/gurupsv/MacMuster/releases/tag/1.0.13"))
        XCTAssertEqual(release?.version, "1.0.13")
        XCTAssertEqual(release?.pageURL.host, "github.com")
    }

    func testParseRejectsForeignOrInsecureLinks() {
        for url in ["https://evil.example/gurupsv/MacMuster/releases/tag/1.0.13",
                    "http://github.com/gurupsv/MacMuster/releases/tag/1.0.13",
                    "https://github.com/other/repo/releases/tag/1.0.13",
                    "file:///Applications/Calculator.app"] {
            XCTAssertNil(UpdateChecker.parseLatestRelease(from: payload(tag: "1.0.13", url: url)), url)
        }
    }

    func testParseRejectsBadPayloads() {
        XCTAssertNil(UpdateChecker.parseLatestRelease(from: Data("not json".utf8)))
        XCTAssertNil(UpdateChecker.parseLatestRelease(from: Data("{}".utf8)))
        XCTAssertNil(UpdateChecker.parseLatestRelease(
            from: payload(tag: "nightly", url: "https://github.com/gurupsv/MacMuster/releases/tag/nightly")))
        XCTAssertNil(UpdateChecker.parseLatestRelease(from: Data(count: UpdateMetrics.maxResponseBytes + 1)))
    }

    // MARK: - Scheduling

    func testCheckDueRules() {
        let now = Date()
        XCTAssertFalse(UpdateChecker.isCheckDue(enabled: false, lastCheck: nil, now: now))
        XCTAssertTrue(UpdateChecker.isCheckDue(enabled: true, lastCheck: nil, now: now))
        XCTAssertFalse(UpdateChecker.isCheckDue(enabled: true, lastCheck: now.addingTimeInterval(-3600), now: now))
        XCTAssertTrue(UpdateChecker.isCheckDue(enabled: true, lastCheck: now.addingTimeInterval(-90_000), now: now))
        XCTAssertTrue(UpdateChecker.isCheckDue(enabled: true, lastCheck: now.addingTimeInterval(3600), now: now))
    }

    func testNextCheckDateOnlyWhenNotDue() {
        let now = Date()
        let justChecked = now.addingTimeInterval(-3600)
        // Off, never checked, overdue, and clock-moved-back all run at the next launch, not at a time.
        XCTAssertNil(UpdateChecker.nextCheckDate(enabled: false, lastCheck: justChecked, now: now))
        XCTAssertNil(UpdateChecker.nextCheckDate(enabled: true, lastCheck: nil, now: now))
        XCTAssertNil(UpdateChecker.nextCheckDate(enabled: true, lastCheck: now.addingTimeInterval(-90_000), now: now))
        XCTAssertNil(UpdateChecker.nextCheckDate(enabled: true, lastCheck: now.addingTimeInterval(3600), now: now))
        // Otherwise the next check lands one interval after the last one.
        XCTAssertEqual(UpdateChecker.nextCheckDate(enabled: true, lastCheck: justChecked, now: now),
                       justChecked.addingTimeInterval(UpdateMetrics.automaticCheckInterval))
    }

    // MARK: - Settings schedule (issue #8: "Last checked" / "Next check")

    /// Pins the boundary the Settings "Next check" row depends on. `isCheckDue` treats a check as due
    /// at *exactly* one interval (`>=`), so at that instant there is no future time left to show and
    /// the row must fall back to "At next launch" rather than a zero/negative countdown.
    func testNextCheckDateIsNilExactlyOneIntervalAfterLastCheck() {
        let now = Date()
        let boundary = now.addingTimeInterval(-UpdateMetrics.automaticCheckInterval)
        XCTAssertTrue(UpdateChecker.isCheckDue(enabled: true, lastCheck: boundary, now: now))
        XCTAssertNil(UpdateChecker.nextCheckDate(enabled: true, lastCheck: boundary, now: now))

        // One second inside the interval the schedule is still answerable.
        let inside = now.addingTimeInterval(-UpdateMetrics.automaticCheckInterval + 1)
        XCTAssertEqual(UpdateChecker.nextCheckDate(enabled: true, lastCheck: inside, now: now),
                       inside.addingTimeInterval(UpdateMetrics.automaticCheckInterval))
    }

    /// The row must derive its time from the injected interval, so the display cannot drift from the
    /// cadence actually used to trigger checks (a second hard-coded constant would show a stale time).
    func testNextCheckDateHonoursInjectedInterval() {
        let now = Date()
        let lastCheck = now.addingTimeInterval(-30)
        XCTAssertEqual(UpdateChecker.nextCheckDate(enabled: true, lastCheck: lastCheck, now: now, minInterval: 60),
                       lastCheck.addingTimeInterval(60))
        XCTAssertNil(UpdateChecker.nextCheckDate(enabled: true, lastCheck: now.addingTimeInterval(-60),
                                                 now: now, minInterval: 60))
    }

    /// "Last checked" renders the persisted stamp, so the stored value must survive the
    /// `Double` round-trip as the exact instant that was saved (a truncated value would misreport
    /// the time, e.g. minutes of drift).
    func testLastUpdateCheckRoundTripsForDisplay() {
        let stamped = Date(timeIntervalSince1970: 1_700_000_000.5)
        PreferencesStore.shared.saveLastUpdateCheck(stamped)
        XCTAssertEqual(PreferencesStore.shared.loadLastUpdateCheck(), stamped)
    }

    /// Every label and fallback rendered by `GeneralSettingsPanel.updateStatusSection` must exist in
    /// the checked-in catalog (AGENTS.md, definition of done #4). The catalog is parsed from disk
    /// rather than via `String(localized:)` because under `swift test` the main bundle carries no
    /// SPM-processed resources, so a missing key would look identical to a present one.
    func testUpdateScheduleLabelsExistInStringCatalog() throws {
        let data = try Data(contentsOf: stringCatalogURL)
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any], "catalog has no 'strings' table")
        let labels = ["Last checked", "Next check", "Never", "At next launch", "Off"]
        XCTAssertEqual(labels.filter { strings[$0] == nil }, [],
                       "Missing Localizable.xcstrings entries for the update schedule rows")
    }

    /// The checked-in string catalog, located from this source file so the suite is portable.
    private var stringCatalogURL: URL {
        URL(fileURLWithPath: #filePath)          // .../Tests/UpdateCheckerTests.swift
            .deletingLastPathComponent()        // .../Tests
            .deletingLastPathComponent()        // repo root
            .appendingPathComponent("Sources/MacMuster/Resources/Localizable.xcstrings")
    }

    // MARK: - Banner state

    func testBannerHiddenWhenOptedOut() {
        XCTAssertNil(UpdateChecker.shared.bannerRelease(enabled: false))
    }

    func testPersistedUpdateRoundTripsAndClears() {
        PreferencesStore.shared.saveAvailableUpdate(version: "9.9.9", url: "https://github.com/gurupsv/MacMuster/releases/tag/9.9.9")
        XCTAssertEqual(PreferencesStore.shared.loadAvailableUpdate()?.version, "9.9.9")
        PreferencesStore.shared.clearAvailableUpdate()
        XCTAssertNil(PreferencesStore.shared.loadAvailableUpdate())
    }

    func testReleaseURLRule() {
        XCTAssertTrue(UpdateChecker.isReleaseURL(URL(string: "https://github.com/gurupsv/MacMuster/releases/tag/1.1.1")!))
        XCTAssertFalse(UpdateChecker.isReleaseURL(URL(string: "https://github.com/other/repo/releases")!))
        XCTAssertFalse(UpdateChecker.isReleaseURL(URL(string: "http://github.com/gurupsv/MacMuster/releases")!))
    }

    // MARK: - Setting

    func testUpdateCheckDefaultsOffAndPersists() {
        XCTAssertFalse(SettingsAppearance().updateCheckEnabled)
        XCTAssertFalse(PreferencesStore.shared.loadUpdateCheckEnabled())
        PreferencesStore.shared.saveUpdateCheckEnabled(true)
        XCTAssertTrue(SettingsAppearance().updateCheckEnabled)
    }
}
