import XCTest
@testable import MacMuster

@MainActor
final class ConstantsTests: XCTestCase {

    func testKeyConstantsHaveExpectedValues() {
        XCTAssertEqual(ScanMetrics.maxRecentApps, 8)
        XCTAssertEqual(WindowMetrics.windowAnimationDelay, 0.1)
        XCTAssertEqual(WindowMetrics.windowMinWidth, 900)
        XCTAssertEqual(WindowMetrics.windowMinHeight, 700)
        XCTAssertEqual(LayoutMetrics.minColumnCount, 4)
        XCTAssertEqual(LayoutMetrics.maxColumnCount, 10)
        XCTAssertEqual(WindowMetrics.settingsWindowWidth, 820)
        XCTAssertEqual(WindowMetrics.settingsWindowHeight, 560)
        XCTAssertEqual(SettingsLayoutMetrics.sidebarWidth, 200)
    }

    // MARK: - UpdateMetrics (Phase 1 + 2)

    func testUpdateMetricsRecentlyUpdatedBadgeWindowIsSevenDays() {
        // Issue #15: the badge window is the fallback for an app the user never launches, and
        // 14 days kept a weekly-updated app badged permanently. 7 days is the requested value.
        XCTAssertEqual(UpdateMetrics.recentlyUpdatedBadgeSeconds, 7 * 24 * 60 * 60,
            "recentlyUpdatedBadgeSeconds should be 7 days")
    }

    func testUpdateMetricsRecentlyUpdatedBadgeWindowIsNoLongerThanNewlyInstalledWindow() {
        // The two windows are intentionally different now: only the recently-updated badge is
        // cleared on launch, so its fallback may be shorter, never longer — a longer fallback
        // would re-create the permanently-stuck badge of issue #15 for weekly updates.
        XCTAssertLessThanOrEqual(UpdateMetrics.recentlyUpdatedBadgeSeconds, ScanMetrics.newlyInstalledWindowSeconds,
            "The recently-updated fallback must not outlast the newly-installed window")
    }

    func testUpdateMetricsMtimeEpsilonIsOneSecond() {
        // 1s matches `IconCacheManager.datesEqualIgnoringSubsecond`'s second-granularity
        // comparison — the epsilon and the icon cache both treat subsecond mtime churn as noise.
        XCTAssertEqual(UpdateMetrics.mtimeDeltaEpsilonSeconds, 1.0,
            "mtimeDeltaEpsilonSeconds should be 1.0 (second granularity)")
    }

    func testUpdateMetricsBadgeSizeRatiosArePositive() {
        XCTAssertGreaterThan(UpdateMetrics.recentlyUpdatedBadgeSymbolSizeRatio, 0,
            "Recently-updated badge symbol size ratio must be positive")
        XCTAssertGreaterThan(UpdateMetrics.runningDotSizeRatio, 0,
            "Running dot size ratio must be positive")
    }
}
