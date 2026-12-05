import Foundation
import Observation

/// Manages keyboard navigation, search state, and category selection.
@MainActor
@Observable
class NavigationSelection {
    var selectedAppIndex: Int = -1
    var scrollTargetIndex: Int?
    var scrollTargetAnchor: ScrollAnchor?
    var launchingAppPath: String?
    var searchTerm: String = "" {
        didSet {
            guard searchTerm != oldValue else { return }
            // A new query makes any earlier index point at a different result (or past the end).
            selectedAppIndex = -1
            searchDebounceTask?.cancel()
            if searchTerm.isEmpty {
                library?.dataVersion += 1
            } else {
                searchDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: ScanMetrics.searchDebounceNanoseconds)
                    guard !Task.isCancelled, let self, let library else { return }
                    library.dataVersion += 1
                }
            }
        }
    }
    private var searchDebounceTask: Task<Void, Never>?
    var selectedCategory: AppCategory = .all {
        didSet { library?.dataVersion += 1; selectedAppIndex = -1 }
    }
    var categoryCounts: [AppCategory: Int] = [:]

    weak var library: LibraryScanState?
    weak var settings: SettingsAppearance?

    init() {
        categoryCounts = [:]
    }

    func selectAppUp() {
        guard let library else { return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard !apps.isEmpty else { return }
        if selectedAppIndex < 0 { selectedAppIndex = 0 }
        else if selectedAppIndex < (settings?.columnCount ?? 4) {
            let cc = settings?.columnCount ?? 4
            let rows = (apps.count + cc - 1) / cc
            selectedAppIndex = selectedAppIndex + (rows - 1) * cc
            if selectedAppIndex >= apps.count { selectedAppIndex = apps.count - 1 }
            scrollTargetAnchor = .bottom
        } else {
            selectedAppIndex -= (settings?.columnCount ?? 4)
            scrollTargetAnchor = .center
        }
        scrollTargetIndex = selectedAppIndex
    }

    func selectAppDown() {
        guard let library else { return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard !apps.isEmpty else { return }
        if selectedAppIndex < 0 { selectedAppIndex = 0 }
        else if selectedAppIndex >= apps.count - (settings?.columnCount ?? 4) {
            selectedAppIndex = selectedAppIndex % (settings?.columnCount ?? 4)
            if selectedAppIndex >= apps.count { selectedAppIndex = apps.count - 1 }
            scrollTargetAnchor = .top
        } else {
            selectedAppIndex += (settings?.columnCount ?? 4)
            scrollTargetAnchor = .center
        }
        scrollTargetIndex = selectedAppIndex
    }

    func selectAppLeft() {
        guard let library else { return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard !apps.isEmpty else { return }
        if selectedAppIndex < 0 { selectedAppIndex = 0 }
        else if selectedAppIndex % (settings?.columnCount ?? 4) == 0 {
            selectedAppIndex -= 1
            if selectedAppIndex < 0 {
                let cc = settings?.columnCount ?? 4
                let lastRowStart = ((apps.count - 1) / cc) * cc
                selectedAppIndex = min(lastRowStart + cc - 1, apps.count - 1)
                scrollTargetAnchor = .bottom
            } else {
                scrollTargetAnchor = .center
            }
        } else {
            selectedAppIndex -= 1
            scrollTargetAnchor = .center
        }
        scrollTargetIndex = selectedAppIndex
    }

    func selectAppRight() {
        guard let library else { return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard !apps.isEmpty else { return }
        if selectedAppIndex < 0 { selectedAppIndex = 0 }
        else if selectedAppIndex % (settings?.columnCount ?? 4) == (settings?.columnCount ?? 4) - 1 {
            selectedAppIndex += 1
            if selectedAppIndex >= apps.count {
            selectedAppIndex = selectedAppIndex % (settings?.columnCount ?? 4)
                if selectedAppIndex >= apps.count { selectedAppIndex = 0 }
                scrollTargetAnchor = .top
            } else {
                scrollTargetAnchor = .center
            }
        } else {
            selectedAppIndex += 1
            if selectedAppIndex >= apps.count {
                // Last cell of a partial row: one step right would land past the end, so wrap
                // to the start like the full-row case does.
                selectedAppIndex = 0
                scrollTargetAnchor = .top
            } else {
                scrollTargetAnchor = .center
            }
        }
        scrollTargetIndex = selectedAppIndex
    }

    func clearScrollTarget() { scrollTargetIndex = nil; scrollTargetAnchor = nil }

    @discardableResult
    func launchSelectedApp() -> Bool {
        guard let library else { return false }
        let displayedApps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard selectedAppIndex >= 0, selectedAppIndex < displayedApps.count else { return false }
        let app = displayedApps[selectedAppIndex]
        if app.isFolder, let folderId = app.folderId {
            library.openFolder(folderId)
            return true
        }
        // Record the launch, so history stays correct whichever path started the app.
        //
        // This passed `appModel: nil`, which skips recording entirely. It is unreachable today —
        // the one production caller guards on `app.isFolder` and the folder branch above returns
        // first — so nothing is currently miscounted. But it is one keybinding away from silently
        // dropping every keyboard-initiated launch out of Recently Launched and Most Used, which
        // is the kind of bug that is noticed months later and never traced back.
        // An update may have changed this app's icon; refresh it on launch, same as mouse clicks
        // do through `AppModel.launchAndDismiss`.
        library.refreshIconIfUpdated(for: app.path)
        ApplicationService.shared.launchApplication(at: app.path) { [weak library] success in
            guard success else { return }
            library?.recordAppLaunch(at: app.path)
        }
        return true
    }

    func clearSearchState() { searchTerm = ""; selectedAppIndex = -1 }

    func selectFirstApp() {
        guard let library else { selectedAppIndex = -1; return }
        guard !library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory).isEmpty else { selectedAppIndex = -1; return }
        selectedAppIndex = 0
    }
    func selectLastApp() {
        guard let library else { selectedAppIndex = -1; return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        selectedAppIndex = apps.count - 1
    }
    func selectNextApp() {
        guard let library else { selectedAppIndex = -1; return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard !apps.isEmpty else { selectedAppIndex = -1; return }
        selectedAppIndex = (selectedAppIndex + 1) % apps.count
    }
    func selectPreviousApp() {
        guard let library else { selectedAppIndex = -1; return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard !apps.isEmpty else { selectedAppIndex = -1; return }
        selectedAppIndex = (selectedAppIndex - 1 + apps.count) % apps.count
    }
    func selectApp(at index: Int) {
        guard let library else { return }
        let apps = library.getDisplayedApps(searchTerm: searchTerm, showFoldersFirst: settings?.showFoldersFirst ?? false, customOrder: library.customOrder, sortOption: library.sortOption, selectedCategory: selectedCategory)
        guard index >= 0, index < apps.count else { return }
        selectedAppIndex = index
    }
}
