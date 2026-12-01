import XCTest
@testable import MacMuster

/// One reset list for every suite. There used to be 21 hand-maintained copies of this helper
/// with 11 different key lists, so a new setting leaked between suites unless someone found
/// and extended every copy. Add a key here when `PreferencesStore` gains one.
///
/// `schemaVersion` is deliberately absent: clearing it would put every suite through the
/// migration path on its next `PreferencesStore` load.
enum TestDefaults {
    static let keys = [
        // Library and folders
        "appFolders", "hiddenAppPaths", "customDirectories", "customDirectoryBookmarks",
        "currentFolderId", "customOrder", "sortOption", "showFoldersFirst", "showHiddenApps",
        // Layout and appearance
        "columnCount", "iconSize", "fontFamily", "fontSize", "fontWeight",
        "glowEnabled", "glowColor", "glowIntensity", "glowWidth", "overlayOpacity",
        "presentationMode", "tintColor", "tintStrength", "pressFeedbackEnabled",
        // Behavior
        "launchMode", "refreshInterval", "hasShownLauncher", "showInDock", "recentAppsEnabled",
        // Launch history and badge baselines
        "recentAppLaunchTimes", "appLaunchCounts", "knownBundleMtimes", "recentlyUpdatedPaths",
    ]

    static func clearAll() {
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

extension XCTestCase {
    /// Resets the `UserDefaults.standard` keys in `TestDefaults.keys`.
    nonisolated func clearAllUserDefaultsState() {
        TestDefaults.clearAll()
    }
}
