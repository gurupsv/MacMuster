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

    // MARK: - Schedule timeline (issue #11: last / next update check in Settings)

    func testNextCheckDateIsOneIntervalAfterLastCheck() throws {
        // Settings' "Next Check Due" must be derived from the last run and the same cadence the
        // launch check uses. A fixed epoch date keeps the assertion independent of the wall clock.
        let lastCheck = Date(timeIntervalSince1970: 1_600_000_000)
        let nextCheck = try XCTUnwrap(UpdateChecker.nextCheckDate(lastCheck: lastCheck))
        XCTAssertEqual(nextCheck.timeIntervalSince1970,
                       lastCheck.timeIntervalSince1970 + UpdateMetrics.automaticCheckInterval)
    }

    func testNextCheckDateNilBeforeFirstCheck() {
        // No persisted timestamp means no prior run, so there is no scheduled time to show; the
        // first automatic check runs at launch (`isCheckDue` treats a nil last check as due).
        XCTAssertNil(UpdateChecker.nextCheckDate(lastCheck: nil))
    }

    func testNextCheckDateAgreesWithCheckDueRule() throws {
        // The displayed "next" time is only honest if the scheduler agrees with it: one second
        // earlier must not be due, and at the shown time it must be due.
        let lastCheck = Date(timeIntervalSince1970: 1_600_000_000)
        let nextCheck = try XCTUnwrap(UpdateChecker.nextCheckDate(lastCheck: lastCheck))
        XCTAssertFalse(UpdateChecker.isCheckDue(enabled: true, lastCheck: lastCheck,
                                                now: nextCheck.addingTimeInterval(-1)))
        XCTAssertTrue(UpdateChecker.isCheckDue(enabled: true, lastCheck: lastCheck, now: nextCheck))
    }

    // MARK: - Advertised next-run time (what the Settings "Next Check Due" row shows)

    func testScheduledCheckDateIsTheNextRunWhileNotDue() throws {
        // The row advertises this value, so for a run that is not yet due it must be the next run:
        // last check plus one interval, and strictly in the future.
        let now = Date(timeIntervalSince1970: 1_600_000_000)
        let lastCheck = now.addingTimeInterval(-3600)
        let scheduled = try XCTUnwrap(UpdateChecker.scheduledCheckDate(lastCheck: lastCheck, now: now))
        XCTAssertEqual(scheduled.timeIntervalSince1970,
                       lastCheck.timeIntervalSince1970 + UpdateMetrics.automaticCheckInterval)
        XCTAssertGreaterThan(scheduled, now, "the advertised next run must be in the future")
    }

    func testScheduledCheckDateNilBeforeFirstCheck() {
        // No prior run means the first check happens at launch, so there is no future time to show;
        // the row renders "At Next Launch" instead.
        XCTAssertNil(UpdateChecker.scheduledCheckDate(lastCheck: nil,
                                                      now: Date(timeIntervalSince1970: 1_600_000_000)))
    }

    func testScheduledCheckDateNilWhenAlreadyDue() {
        // Regression for issue #11: the row first rendered lastCheck + interval unconditionally, so
        // an app left running past the interval advertised a check time that had already passed. A
        // run that is due has no future time to advertise.
        let now = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertNil(UpdateChecker.scheduledCheckDate(
            lastCheck: now.addingTimeInterval(-UpdateMetrics.automaticCheckInterval), now: now))
        XCTAssertNil(UpdateChecker.scheduledCheckDate(
            lastCheck: now.addingTimeInterval(-2 * UpdateMetrics.automaticCheckInterval), now: now))
    }

    func testScheduledCheckDateNilForFutureLastCheck() {
        // A last check in the future (clock change) is treated as due by `isCheckDue`; the row must
        // follow the scheduler rather than advertise a time from the shifted timeline.
        let now = Date(timeIntervalSince1970: 1_600_000_000)
        XCTAssertNil(UpdateChecker.scheduledCheckDate(lastCheck: now.addingTimeInterval(3600), now: now))
    }

    func testScheduledCheckDateBoundaryMatchesCheckDue() throws {
        // One second before the schedule the row advertises that time; at that exact instant the
        // scheduler calls a check due and the row stops advertising it (it flips to "On Next
        // Launch"), so the displayed timeline can never disagree with the scheduler.
        let now = Date(timeIntervalSince1970: 1_600_000_000)
        let lastCheck = now.addingTimeInterval(1 - UpdateMetrics.automaticCheckInterval)
        let scheduled = try XCTUnwrap(UpdateChecker.scheduledCheckDate(lastCheck: lastCheck, now: now))
        XCTAssertEqual(scheduled.timeIntervalSince1970, now.timeIntervalSince1970 + 1)
        XCTAssertTrue(UpdateChecker.isCheckDue(enabled: true, lastCheck: lastCheck, now: scheduled))
        XCTAssertNil(UpdateChecker.scheduledCheckDate(lastCheck: lastCheck, now: scheduled))
    }

    // MARK: - Recording a check (a failed fetch is not a run)

    private func release(_ version: String) throws -> UpdateChecker.Release {
        UpdateChecker.Release(version: version,
                              pageURL: try XCTUnwrap(URL(string: "https://github.com/gurupsv/MacMuster/releases/tag/v\(version)")))
    }

    func testFailedFetchDoesNotRecordACheck() {
        // Offline at launch must not look like a run: the timestamp stays untouched so Settings
        // does not claim a check happened and the next launch retries instead of waiting a day.
        let checker = UpdateChecker.shared
        let before = checker.lastCheckDate
        let outcome = checker.applyCheckResult(nil, current: "1.0.0", at: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(checker.lastCheckDate, before)
        XCTAssertNil(PreferencesStore.shared.loadLastUpdateCheck())
    }

    func testFailedFetchKeepsPreviousSuccessfulCheck() throws {
        let checker = UpdateChecker.shared
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        _ = checker.applyCheckResult(try release("1.0.0"), current: "1.0.0", at: first)
        _ = checker.applyCheckResult(nil, current: "1.0.0", at: first.addingTimeInterval(3600))
        XCTAssertEqual(checker.lastCheckDate, first)
        XCTAssertEqual(try XCTUnwrap(PreferencesStore.shared.loadLastUpdateCheck()).timeIntervalSince1970,
                       first.timeIntervalSince1970, accuracy: 0.001)
    }

    func testSuccessfulUpToDateResponseRecordsOneTimestampEverywhere() throws {
        let checker = UpdateChecker.shared
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let outcome = checker.applyCheckResult(try release("1.0.0"), current: "1.0.0", at: at)
        XCTAssertEqual(outcome, .upToDate)
        XCTAssertEqual(checker.lastCheckDate, at, "the observed value Settings reads")
        XCTAssertEqual(try XCTUnwrap(PreferencesStore.shared.loadLastUpdateCheck()).timeIntervalSince1970,
                       at.timeIntervalSince1970, accuracy: 0.001, "the value the scheduler reads")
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

    // MARK: - Persisted timestamp -> display state

    func testPersistedLastCheckDrivesNextCheckDerivation() throws {
        // Issue #11: the Settings window shows the timestamp the checker persists, and derives the
        // next run from it. That only works if the persisted `Double` round-trips back to the same
        // instant — a lost or shifted value would show a wrong "Next Check Due".
        let stored = Date(timeIntervalSince1970: 1_600_000_000)
        PreferencesStore.shared.saveLastUpdateCheck(stored)
        let reloaded = try XCTUnwrap(PreferencesStore.shared.loadLastUpdateCheck())
        XCTAssertEqual(reloaded.timeIntervalSince1970, stored.timeIntervalSince1970, accuracy: 0.001)
        // Assert the concrete next time (not two derived values against each other), so a helper
        // that returned nil would fail here instead of comparing nil == nil.
        let nextCheck = try XCTUnwrap(UpdateChecker.nextCheckDate(lastCheck: reloaded))
        XCTAssertEqual(nextCheck.timeIntervalSince1970,
                       stored.timeIntervalSince1970 + UpdateMetrics.automaticCheckInterval,
                       accuracy: 0.001,
                       "The persisted timestamp must feed the same schedule derivation the view uses")
    }

    // MARK: - L1: release link cannot escape the project's releases path

    func testReleaseURLRejectsDotSegmentsAndEncodings() throws {
        for hostile in [
            "https://github.com/gurupsv/MacMuster/releases/../../evil/x",
            "https://github.com/gurupsv/MacMuster/releases/%2e%2e/%2e%2e/evil/x",
            "https://github.com/gurupsv/MacMuster/releases/%2E%2E/evil",
            "https://github.com/gurupsv/MacMuster/releases/./../../evil",
            "https://github.com/gurupsv/MacMuster/releases%2f..%2fevil",
            "https://github.com/gurupsv/MacMuster/releasesX",
            "https://user@github.com/gurupsv/MacMuster/releases/tag/1.0.0",
            "https://github.com:8443/gurupsv/MacMuster/releases/tag/1.0.0",
        ] {
            XCTAssertFalse(UpdateChecker.isReleaseURL(try XCTUnwrap(URL(string: hostile))), hostile)
            XCTAssertNil(UpdateChecker.parseLatestRelease(from: payload(tag: "9.9.9", url: hostile)), hostile)
        }
    }

    func testReleaseURLStillAcceptsRealReleaseLinks() throws {
        for good in ["https://github.com/gurupsv/MacMuster/releases",
                     "https://github.com/gurupsv/MacMuster/releases/tag/1.1.1",
                     "https://github.com/gurupsv/MacMuster/releases/tag/v1.1.1-beta1"] {
            XCTAssertTrue(UpdateChecker.isReleaseURL(try XCTUnwrap(URL(string: good))), good)
        }
    }

    // MARK: - L2: the body is capped while it streams

    func testCollectReturnsTheBytesWithinTheLimit() async throws {
        let stream = AsyncStream<UInt8> { continuation in
            for byte in Array("hello".utf8) { continuation.yield(byte) }
            continuation.finish()
        }
        let data = try await UpdateChecker.collect(stream, upTo: 5)
        XCTAssertEqual(data, Data("hello".utf8))
    }

    func testCollectStopsReadingPastTheLimit() async throws {
        // Endless: if `collect` read to the end instead of stopping at the cap, this would hang.
        let endless = AsyncStream<UInt8>(unfolding: { 0x41 })
        let data = try await UpdateChecker.collect(endless, upTo: 1_024)
        XCTAssertNil(data, "More than the limit must be refused, and reading must stop there")
    }

    // MARK: - L3: a second check joins the one in flight

    func testConcurrentChecksShareOneFetch() async throws {
        let checker = UpdateChecker.shared
        let original = checker.fetcher
        defer { checker.fetcher = original }
        let counter = FetchCounter()
        let latest = try release("1.0.0")
        checker.fetcher = {
            await counter.increment()
            try? await Task.sleep(nanoseconds: 100_000_000)
            return latest
        }

        async let first = checker.check(current: "1.0.0")
        async let second = checker.check(current: "1.0.0")
        let outcomes = await [first, second]

        XCTAssertEqual(outcomes, [.upToDate, .upToDate],
            "A check started while another runs must report that check's result, not a failure")
        let fetches = await counter.count
        XCTAssertEqual(fetches, 1, "Both callers should share one network request")
    }

    func testCheckRunsAgainOnceTheFirstHasFinished() async throws {
        let checker = UpdateChecker.shared
        let original = checker.fetcher
        defer { checker.fetcher = original }
        let counter = FetchCounter()
        let latest = try release("1.0.0")
        checker.fetcher = { await counter.increment(); return latest }

        _ = await checker.check(current: "1.0.0")
        _ = await checker.check(current: "1.0.0")
        let fetches = await counter.count
        XCTAssertEqual(fetches, 2, "Joining applies only while a check is in flight")
    }
}

private actor FetchCounter {
    private(set) var count = 0
    func increment() { count += 1 }
}
