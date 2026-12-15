import Foundation
import AppKit
import Observation

/// The icon one grid cell draws, observable on its own.
///
/// `@Observable` tracks whole properties, so a cell that reads its icon out of `appPathIndex`
/// depends on the *entire* index: every icon batch that lands — about seven on a cold launch of
/// a 400-app library — invalidated and re-rendered every visible cell, not just the ones whose
/// icons arrived. One slot per path narrows that dependency to the cell's own icon.
@MainActor
@Observable
final class IconSlot {
    var icon: NSImage?
    /// The running-app dot and the recently-updated sparkle for this path, held here rather than
    /// read from `runningAppPaths` / `recentlyUpdatedPaths` by every cell. Those are single
    /// observed `Set`s, so a cell that asked `contains(path)` depended on the whole set: any app
    /// anywhere on the system launching or quitting re-evaluated every materialized cell (20 cell
    /// bodies per launch or quit, measured). With a flag per path only the one cell whose app
    /// changed is invalidated. `LibraryScanState` keeps these in step with the sets.
    var isRunning = false
    var isRecentlyUpdated = false
    init(icon: NSImage?, isRunning: Bool = false, isRecentlyUpdated: Bool = false) {
        self.icon = icon
        self.isRunning = isRunning
        self.isRecentlyUpdated = isRecentlyUpdated
    }
}

/// Manages the application library: scanning, folders, icon caching, smart categories, and display ordering.
@MainActor
@Observable
class LibraryScanState {
    var isLoading = true
    var displayOrder: [Application] = []
    var appPathIndex: [String: Application] = [:]
    var dataVersion: Int = 0
    @ObservationIgnored
    var iconLoader: @MainActor ([Application]) async -> [(String, NSImage)] = { apps in
        await IconService.shared.loadMissingIcons(for: apps, force: true)
    }
    @ObservationIgnored
    var iconRefreshScheduler: @MainActor (UInt64) async -> Void = { delay in
        try? await Task.sleep(nanoseconds: delay)
    }
    /// The quiet period a filesystem-triggered rescan waits for. A seam so tests can prove that a
    /// user-initiated directory change skips it, without depending on the real one-second wait.
    @ObservationIgnored
    var fileSystemSettleDelay: UInt64 = ScanMetrics.installSettleNanoseconds
    private struct ScanCache {
        let dirMtimes: [String: Date]
        let timestamp: Date
    }
    private var scanCache: ScanCache?
    @ObservationIgnored private var pendingIconRefreshScopes = Set<String>()
    /// Each catalogued bundle's inode as of the last scan that was allowed to record it. A
    /// directory-only event names a folder, not an app, so without this every app in that folder
    /// looked "possibly replaced": one install into `/Applications` force-re-decoded the whole
    /// folder. A bundle swapped in by rename gets a new inode even when it keeps its old mtime,
    /// so comparing inodes narrows the refresh to the app that was actually replaced.
    @ObservationIgnored private var bundleFileNumbers: [String: UInt64] = [:]
    var hiddenAppPaths: Set<String> = [] {
        didSet { dataVersion += 1; PreferencesStore.shared.saveHiddenApps(hiddenAppPaths); updateFilteredApps() }
    }
    var customDirectories: [String] = [] {
        didSet {
            let validated = customDirectories.filter { ApplicationScanner.isValidCustomDirectory($0) }
            allScanDirectories = Self.defaultScanDirectories + validated
            PreferencesStore.shared.saveCustomDirectories(customDirectories)
        }
    }
    var allScanDirectories: [String] = [] {
        didSet {
            // Re-point the watcher at the new set and rescan, since the apps on offer just
            // changed. Skipped until the initial load has run, which is what starts the watcher
            // in the first place, and skipped when the value didn't actually change so redundant
            // assignments (e.g. re-saving the same custom directories) don't invalidate every
            // display cache for nothing. This only fires from a config change (`customDirectories`
            // add/remove) — a deliberate user action, not filesystem churn — so it schedules with
            // no settle delay rather than the 1s one FSEvents-driven calls use; a plain `.scheduled`
            // refresh would not do here either: adding or removing a directory moves no mtime, so
            // the staleness guard would skip the very rescan the change calls for.
            guard !isLoading, oldValue != allScanDirectories else { return }
            dataVersion += 1
            startWatchingScanDirectories()
            scheduleFileSystemRescan(delay: 0)
        }
    }
    private var customDirectoryBookmarks: [String: Data] = [:]
    private var activeSecurityScopedURLs: [String: URL] = [:]
    var folders: [AppFolder] = [] {
        didSet { FolderStore.shared.folders = folders; cachedAppsInAnyFolder = nil }
    }
    var cachedAppsInAnyFolder: Set<String>?
    var currentFolderId: String? = nil {
        didSet { dataVersion += 1; PreferencesStore.shared.saveCurrentFolderId(currentFolderId) }
    }
    /// App paths currently flagged as recently updated (bundle mtime jumped since the previous
    /// scan). Driven by `RecentlyUpdatedTracker`; read by `AppIconView` to show a sparkles
    /// badge. `@Observable` propagates changes to the UI without manual `dataVersion` bumps.
    var recentlyUpdatedPaths: Set<String> = [] {
        didSet {
            dataVersion += 1
            recentlyUpdatedMirror = recentlyUpdatedPaths
            syncBadge(\.isRecentlyUpdated, from: oldValue, to: recentlyUpdatedPaths)
        }
    }
    /// Filesystem paths of currently-running app bundles. Driven by `RunningAppTracker`
    /// (NSWorkspace launch/terminate notifications); read by `AppIconView` to show a running
    /// dot. `@Observable` propagates changes to the UI. Folder entries (synthetic) are never
    /// added here — they aren't launchable processes.
    ///
    /// Deliberately does **not** bump `dataVersion`. That counter invalidates
    /// `cachedDisplayedApps`, and no display decision reads this set — which apps are shown, in
    /// what order, and under which category are all independent of whether an app is running.
    /// The badge is read straight from this property in `AppIconView`, so `@Observable` already
    /// re-renders the affected cells. Bumping here would recompute the whole grid (filter +
    /// category + sort over every app) every time *any* app on the system launches or quits.
    var runningAppPaths: Set<String> = [] {
        didSet {
            runningMirror = runningAppPaths
            syncBadge(\.isRunning, from: oldValue, to: runningAppPaths)
        }
    }
    /// Copies of the two sets that Observation does not track, for `makeSlot`: it runs from view
    /// bodies, and reading the observed sets there would make that cell depend on the whole set —
    /// the dependency the per-path flags exist to remove.
    @ObservationIgnored private var runningMirror: Set<String> = []
    @ObservationIgnored private var recentlyUpdatedMirror: Set<String> = []
    var _recentApps: [Application] = []
    var _mostUsedApps: [Application] = []
    // INVARIANT: every writer of `customOrder` must go through this property (or bump
    // `dataVersion` separately). `DisplayQuery` does not include `customOrder` because it is a
    // dictionary, too costly to compare on every `getDisplayedApps` call. The cache stays correct
    // only because each mutation here bumps `dataVersion`, which invalidates `cachedDisplayedApps`.
    // Adding a new code path that mutates the drag order without this bump will silently serve a
    // stale grid.
    var customOrder: [String: Int] = [:] {
        didSet { dataVersion += 1; PreferencesStore.shared.saveCustomOrder(customOrder) }
    }
    var sortOption: ApplicationSorter.SortOption = .name {
        didSet { dataVersion += 1; PreferencesStore.shared.saveSortOption(sortOption.rawValue) }
    }

    /// Everything about a `getDisplayedApps` request that changes its answer.
    ///
    /// The cache used to key on `dataVersion` alone and ignore the arguments entirely. That held
    /// together only because every setter feeding those arguments also bumps `dataVersion` — an
    /// unwritten invariant spread across several files, where the penalty for breaking it is a
    /// silently stale grid rather than a failure. `customOrder` is still covered that way: it is
    /// a dictionary, too costly to compare per call, and its own observer bumps `dataVersion`.
    struct DisplayQuery: Equatable {
        let version: Int
        let searchTerm: String
        let showFoldersFirst: Bool
        let sortOption: ApplicationSorter.SortOption
        let selectedCategory: AppCategory
    }
    var cachedDisplayedApps: (query: DisplayQuery, apps: [Application])?
    /// Per-path icon holders read by `AppIconView`; see `IconSlot`. One per indexed app, kept in
    /// step by `rebuildAppPathIndex`; folder tiles get theirs on first request. Ignored by
    /// Observation itself — the slots are the observable part, and handing one out must not
    /// count as a mutation.
    @ObservationIgnored private var iconSlots: [String: IconSlot] = [:]
    var isScanning = false
    private var refreshTimer: Timer?
    private var cacheRefreshTimer: Timer?
    private var directoryWatcher: DirectoryWatcher?
    private var pendingRescanTask: Task<Void, Never>?
    private var pendingRescanTaskID: UUID?
    private var pendingImmediateRescan = false
    private var pendingRescanAfterCurrent = false
    private var pendingIconRefreshTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private var pendingIconRefreshScheduleTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    weak var settings: SettingsAppearance?
    weak var navigation: NavigationSelection?

    init() {
        loadHiddenApps()
        // Reset FolderStore singleton to ensure test isolation and fresh state on each initialization.
        if let savedFolders = PreferencesStore.shared.loadFolders() { folders = savedFolders } else { folders = []; FolderStore.shared.folders = [] }
        loadCustomOrder()
        loadCurrentFolderId()
        loadSortOption()
        loadCustomDirectories()
        loadRecentLaunchTimes()
        // Load the persisted mtime baseline and any surviving "recently updated" entries before
        // the first scan runs, so the first `detectUpdatedApps` call measures deltas against the
        // pre-relaunch baseline rather than treating every app as freshly updated.
        RecentlyUpdatedTracker.shared.loadFromDefaults()
        recentlyUpdatedPaths = Set(RecentlyUpdatedTracker.shared.recentlyUpdated.keys)
    }

    /// Re-reads the persisted library state into this live object, then rebuilds the derived
    /// views that depend on it.
    ///
    /// Used after a backup restore. `BackupManager.apply` writes to `PreferencesStore` and
    /// `FolderStore`, neither of which feeds back into this object — `folders`' observer pushes
    /// *to* `FolderStore`, not from it — so the restored library sat on disk while the grid went
    /// on showing the pre-restore folders, ordering and hidden apps until the next launch.
    ///
    /// Does not rescan: a restore changes how the apps on disk are organised, not which apps
    /// exist. `customDirectories` is the exception — its observer re-points the watcher and
    /// triggers a rescan on its own when the directory set actually changed.
    func reloadFromPersistence() {
        hiddenAppPaths = PreferencesStore.shared.loadHiddenApps() ?? []
        folders = PreferencesStore.shared.loadFolders() ?? []
        customOrder = PreferencesStore.shared.loadCustomOrder() ?? [:]
        // A restored id can name a folder the archive doesn't contain (or one re-keyed on load).
        let restoredFolderId = PreferencesStore.shared.loadCurrentFolderId()
        currentFolderId = folders.contains(where: { $0.id == restoredFolderId }) ? restoredFolderId : nil
        loadSortOption()
        loadCustomDirectories()

        cachedAppsInAnyFolder = nil
        cachedDisplayedApps = nil
        dataVersion += 1
        rebuildAppPathIndex()
        updateRecentApps()
        updateFilteredApps()
        // Folder icons are composited from member icons, and membership just changed wholesale.
        regenerateFolderIcons(changedAppPaths: [])
    }

    private func loadCustomOrder() {
        if let order = PreferencesStore.shared.loadCustomOrder() { customOrder = order }
    }
    private func loadCurrentFolderId() {
        currentFolderId = PreferencesStore.shared.loadCurrentFolderId()
    }
    private func loadSortOption() {
        if let raw = PreferencesStore.shared.loadSortOption(), let option = ApplicationSorter.SortOption(rawValue: raw) { sortOption = option } else { sortOption = .name }
    }

    func startLoading() async {
        guard isLoading else { return }
        // Reclaim cache directories from superseded key schemes, which nothing else deletes.
        IconCacheManager.shared.removeSupersededCaches()
        let allDirs = currentScanDirectories
        let (result, bundleFileNumbers) = await Task.detached(priority: .userInitiated) {
            let result = ApplicationScanner.shared.scanDirectories(directories: allDirs)
            return (result, Self.readBundleFileNumbers(of: result.apps))
        }.value
        // The baseline the watcher's directory events are later compared against.
        recordBundleFileNumbers(bundleFileNumbers, scannedApps: result.apps)
        self.displayOrder = self.sortedApplications(result.apps)
        rebuildAppPathIndex()
        dataVersion += 1
        self.updateFilteredApps()
        self.setupRefreshTimer()
        self.startWatchingScanDirectories()
        isLoading = false
        await self.loadMissingIcons()
        self.updateRecentApps()
        updateRecentlyUpdatedBadges()
    }

    private func loadHiddenApps() {
        if let paths = PreferencesStore.shared.loadHiddenApps() { hiddenAppPaths = paths }
    }
    private func loadCustomDirectories() {
        customDirectoryBookmarks = PreferencesStore.shared.loadCustomDirectoryBookmarks() ?? [:]
        if let dirs = PreferencesStore.shared.loadCustomDirectories() {
            // `customDirectories`'s own `didSet` already computes `allScanDirectories` as
            // `defaultScanDirectories + validated` — assigning it again here with the raw,
            // unvalidated `dirs` overwrote that with whatever was persisted, unchecked. A crafted
            // backup archive (or a directory that became invalid since it was saved, e.g. turned
            // into a symlink) would reach `DirectoryWatcher` and every scan with no validation at
            // all, even though `currentScanDirectories` re-validates on every read elsewhere.
            customDirectories = dirs
            resolveCustomDirectoryAccess(for: dirs)
        } else {
            allScanDirectories = Self.defaultScanDirectories
        }
    }
    /// The directories to scan *right now*, with the custom entries re-validated against the
    /// filesystem as it currently is.
    ///
    /// `allScanDirectories` holds the configured set, validated when it was last assigned — on
    /// add, on remove, and at launch. Scans run every few minutes and on every filesystem event,
    /// so between assignments a validated directory could be replaced with a symlink and every
    /// subsequent scan would follow it. Re-filtering here closes that window.
    ///
    /// The default directories are never re-validated, deliberately. They are the OS-owned
    /// install locations, and a check that somehow rejected one would silently empty the
    /// launcher — a far worse outcome than the narrow case this guards against.
    var currentScanDirectories: [String] {
        Self.defaultScanDirectories + customDirectories.filter { ApplicationScanner.isValidCustomDirectory($0) }
    }

    private func resolveCustomDirectoryAccess(for paths: [String]) {
        for path in paths {
            guard let bookmarkData = customDirectoryBookmarks[path] else { continue }
            var isStale = false
            guard let url = try? URL(resolvingBookmarkData: bookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) else { continue }
            if url.startAccessingSecurityScopedResource() { activeSecurityScopedURLs[path] = url }
        }
    }
    private func loadRecentLaunchTimes() {
        RecentAppsTracker.shared.loadRecentLaunchTimes()
        updateRecentApps()
    }

    private func setupRefreshTimer() {
        rescheduleRefreshTimer()
        cacheRefreshTimer?.invalidate()
        cacheRefreshTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshCachedIcons() }
        }
    }

    /// (Re)builds the periodic scan timer at the currently configured interval.
    ///
    /// Separate from the six-hourly icon-cache timer so changing the scan interval does not also
    /// restart that one. Called on initial load and again whenever the user changes the interval
    /// in Settings — the timer was previously built once and never rebuilt, so a changed interval
    /// was persisted and then ignored until the next launch.
    func rescheduleRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: settings?.refreshInterval ?? ScanMetrics.refreshIntervalDefault, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isScanning else { return }
                await self.refreshDisplayOrder()
            }
        }
    }

    /// The interval the live scan timer is currently firing at, or nil when it is not scheduled.
    /// Exposed so a test can assert the timer really was rebuilt rather than just the value stored.
    var activeRefreshTimerInterval: TimeInterval? { refreshTimer?.timeInterval }

    /// When the six-hourly icon-cache timer next fires. Exposed so a test can assert that
    /// rescheduling the scan timer leaves this one alone — they used to be rebuilt together, so
    /// every interval change pushed the cache refresh out by another six hours.
    var activeCacheRefreshTimerFireDate: Date? { cacheRefreshTimer?.fireDate }

    /// Subscribes to filesystem changes in the scanned directories so a newly installed app shows
    /// up in seconds instead of waiting out the refresh interval. The periodic timer stays as a
    /// backstop for anything the watcher misses (a stream dropped across sleep, a directory that
    /// did not exist when the watcher started).
    private func startWatchingScanDirectories() {
        let watcher = directoryWatcher ?? DirectoryWatcher(
            onChange: { [weak self] in
                Task { @MainActor in self?.scheduleFileSystemRescan() }
            },
            onBundleChange: { [weak self] path in
                Task { @MainActor in self?.scheduleIconRefresh(for: path) }
            },
            onDirectoryChange: { [weak self] paths in
                Task { @MainActor in
                    guard let self else { return }
                    self.noteDirectoryChanges(paths)
                }
            }
        )
        directoryWatcher = watcher
        watcher.start(paths: allScanDirectories)
    }

    /// Coalesces a burst of filesystem events into one rescan, after settling for `delay`.
    ///
    /// Installing an app is hundreds of writes over a noticeable stretch of time, and scanning
    /// partway through would surface a half-copied bundle. Each FSEvents-driven call pushes the
    /// rescan out, so the scan lands once the directory has been quiet for `delay`
    /// (`fileSystemSettleDelay` when nil, which is the default). A directory add/remove is a
    /// deliberate user action rather than filesystem churn, so it passes `delay: 0` to skip that
    /// settle — but still goes through here rather than calling `refreshDisplayOrder` directly,
    /// so a scan already in flight gets queued behind instead of silently dropped.
    private func scheduleFileSystemRescan(delay: UInt64? = nil) {
        let delay = delay ?? fileSystemSettleDelay
        if delay > 0, pendingImmediateRescan {
            // A user-requested directory removal/addition already has an immediate scan queued.
            // Keep any watcher event that arrives during it for a follow-up instead of delaying it.
            pendingRescanAfterCurrent = true
            return
        }
        pendingRescanTask?.cancel()
        let id = UUID()
        pendingRescanTaskID = id
        pendingImmediateRescan = delay == 0
        pendingRescanTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.pendingRescanTaskID == id {
                    self.pendingRescanTask = nil
                    self.pendingRescanTaskID = nil
                    let shouldRescanAgain = self.pendingRescanAfterCurrent
                    self.pendingRescanAfterCurrent = false
                    self.pendingImmediateRescan = false
                    if shouldRescanAgain { self.scheduleFileSystemRescan() }
                }
            }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard let self, !Task.isCancelled else { return }

            // `refreshDisplayOrder` drops the request outright if a scan is already running, so
            // wait one out rather than losing the event that prompted this. Polls on
            // `scanCompletionPollNanoseconds`, not `delay`/`installSettleNanoseconds` — those are
            // burst-coalescing delays, unrelated to how quickly a finished scan should be noticed.
            while isScanning {
                try? await Task.sleep(nanoseconds: ScanMetrics.scanCompletionPollNanoseconds)
                if Task.isCancelled { return }
            }
            await refreshDisplayOrder(reason: .fileSystemEvent)
        }
    }

    /// Retains ambiguous directory events until a watcher-driven scan can target their catalogued apps.
    func noteDirectoryChanges(_ paths: [String]) {
        pendingIconRefreshScopes.formUnion(paths.map { ($0 as NSString).standardizingPath })
    }

    /// True when the app's scanned or resolved path is a scope or lies beneath one.
    private static func isUnder(_ app: Application, anyOf scopes: Set<String>) -> Bool {
        guard !scopes.isEmpty else { return false }
        return scopes.contains { scope in
            [app.path, app.resolvedPath].contains { $0 == scope || $0.hasPrefix(scope + "/") }
        }
    }

    /// Reads each scanned bundle's inode. One `stat` per app, run inside the scan's detached task,
    /// next to the scan's own per-app `stat`. `attributesOfItem` does not follow a symlinked
    /// bundle, matching the scanner.
    nonisolated static func readBundleFileNumbers(of apps: [Application]) -> [String: UInt64] {
        var numbers: [String: UInt64] = [:]
        numbers.reserveCapacity(apps.count)
        for app in apps where !app.isFolder {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: app.path),
                  let number = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else { continue }
            numbers[app.path] = number
        }
        return numbers
    }

    /// Replaces the inode baseline with this scan's readings, except for apps under a scope that
    /// no watcher-driven scan has consumed yet. Those keep their pre-event baseline (or stay
    /// unrecorded), so a scheduled scan that lands first cannot erase the evidence of a replacement.
    private func recordBundleFileNumbers(_ fresh: [String: UInt64], scannedApps: [Application]) {
        var updated: [String: UInt64] = [:]
        updated.reserveCapacity(fresh.count)
        for app in scannedApps where !app.isFolder {
            if Self.isUnder(app, anyOf: pendingIconRefreshScopes) {
                if let baseline = bundleFileNumbers[app.path] { updated[app.path] = baseline }
            } else if let number = fresh[app.path] {
                updated[app.path] = number
            }
        }
        bundleFileNumbers = updated
    }

    @discardableResult
    func scheduleIconRefresh(for observedBundlePath: String) -> Task<Void, Never>? {
        guard let path = catalogPath(forObservedBundle: observedBundlePath) else { return nil }
        pendingIconRefreshScheduleTasks[observedBundlePath]?.task.cancel()
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let scheduler = self?.iconRefreshScheduler else { return }
            await scheduler(ScanMetrics.installSettleNanoseconds)
            guard !Task.isCancelled, let self else { return }
            await self.refreshIconTask(for: path).value
            if self.pendingIconRefreshScheduleTasks[observedBundlePath]?.id == id {
                self.pendingIconRefreshScheduleTasks[observedBundlePath] = nil
            }
        }
        pendingIconRefreshScheduleTasks[observedBundlePath] = (id, task)
        return task
    }

    private func catalogPath(forObservedBundle observedPath: String) -> String? {
        if appPathIndex[observedPath] != nil { return observedPath }
        return appPathIndex.first { path, app in
            !app.isFolder && app.resolvedPath == observedPath
        }?.key
    }

    /// Launch-time refresh. Every launch calls this, so an unchanged bundle must cost one `stat` and
    /// a cache hit, not a decode: an unconditional forced decode here defeated the icon cache on
    /// every click. A refresh already pending for this app is joined, not replaced. A bundle-change
    /// refresh is forced for a reason the cache cannot see (a nested `.icns` rewrite leaves the root
    /// mtime alone), so a fresh-looking cache must not turn that pending refresh into a no-op.
    @discardableResult
    func refreshIconIfStaleTask(for path: String) -> Task<Void, Never> {
        if let pending = pendingIconRefreshTasks[path]?.task { return pending }
        return refreshIconTask(for: path, onlyIfStale: true)
    }

    @discardableResult
    func refreshIconTask(for path: String, onlyIfStale: Bool = false) -> Task<Void, Never> {
        let previous = pendingIconRefreshTasks[path]?.task
        previous?.cancel()
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            await self.refreshIcon(for: path, onlyIfStale: onlyIfStale, loadIcons: self.iconLoader)
            if self.pendingIconRefreshTasks[path]?.id == id {
                self.pendingIconRefreshTasks[path] = nil
            }
        }
        pendingIconRefreshTasks[path] = (id, task)
        return task
    }

    /// Re-decodes one app icon and republishes its tile and any folder composites that contain it.
    /// `onlyIfStale` skips the decode when the cache still matches the bundle (launch path); a
    /// forced refresh always decodes, bypassing the cache so nested-resource updates are visible
    /// even when the bundle root's mtime did not move. The loader is an internal test seam.
    func refreshIcon(
        for path: String,
        onlyIfStale: Bool = false,
        loadIcons: @MainActor ([Application]) async -> [(String, NSImage)] = { apps in
            await IconService.shared.loadMissingIcons(for: apps, force: true)
        }
    ) async {
        guard let app = appPathIndex[path], !app.isFolder else { return }
        let appearance = IconAppearance.current
        // One detached hop for both checks: the existence check guards against a bundle deleted
        // during the settle delay, which must not be replaced by a generic icon.
        let needsDecode: Bool = await Task.detached(priority: .utility) { () -> Bool in
            guard FileManager.default.fileExists(atPath: path) else { return false }
            return !onlyIfStale || !IconCacheManager.shared.isCachedIconFresh(for: path, appearance: appearance)
        }.value
        guard needsDecode else { return }
        let refreshedIcons = await loadIcons([app])
        guard !Task.isCancelled else { return }
        if !refreshedIcons.isEmpty { applyLoadedIcons(refreshedIcons) }
    }

    func cleanupTimerAndObservers() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        cacheRefreshTimer?.invalidate()
        cacheRefreshTimer = nil
        pendingRescanTask?.cancel()
        pendingRescanTask = nil
        pendingRescanTaskID = nil
        pendingImmediateRescan = false
        pendingRescanAfterCurrent = false
        for entry in pendingIconRefreshTasks.values { entry.task.cancel() }
        pendingIconRefreshTasks.removeAll()
        for entry in pendingIconRefreshScheduleTasks.values { entry.task.cancel() }
        pendingIconRefreshScheduleTasks.removeAll()
        directoryWatcher?.stop()
        directoryWatcher = nil
        // Flush any pending badge state so a quit right after a detected update doesn't lose it.
        RecentlyUpdatedTracker.shared.persist()
        RunningAppTracker.shared.stop()
    }

    /// Called when the system appearance (light/dark) changes. Re-decodes all cached icons
    /// under the new appearance so theme-aware icons pick up the correct variant.
    func handleAppearanceChange() {
        // Nil all app icons so they re-decode with the new appearance.
        displayOrder = displayOrder.map { app in
            var updated = app
            updated.icon = nil
            return updated
        }
        // The icons now being discarded were rendered under the *previous* appearance, whose
        // memory-cache entries nothing will serve again until the theme toggles back. Evict
        // them rather than leaving their bitmaps resident alongside the new variants (the
        // on-disk copies stay, so toggling back re-reads instead of re-rasterizing).
        let current = IconAppearance.current
        IconCacheManager.shared.evictMemoryVariants(
            for: displayOrder.map(\.path),
            appearance: current == .dark ? .light : .dark
        )
        rebuildAppPathIndex()
        dataVersion += 1

        // Evict folder icons so they regenerate with the new app icons.
        regenerateFolderIcons(changedAppPaths: [])

        cachedDisplayedApps = nil

        // Re-load and decode all icons under the new appearance.
        Task { @MainActor in
            await self.loadMissingIcons()
        }
    }

    /// The apps to decode icons for first, ahead of the rest of `displayOrder`.
    ///
    /// `displayOrder`'s own prefix is the raw scan order, which includes every app tucked away
    /// inside a folder — invisible until that folder is opened. On a library with folders, those
    /// hidden members can fill most of the priority batch, pushing the loose apps actually on
    /// screen into a later, sequentially-awaited chunk: blank icons on first launch until
    /// something (e.g. opening and leaving a folder) forces enough of the background loop to
    /// catch up. Prioritize by what `getDisplayedApps()` would put on the root page right now
    /// instead, topping up with raw scan order if that page has fewer apps than the batch size.
    func priorityIconLoadOrder() -> [Application] {
        let rootApps = getDisplayedApps(searchTerm: "", showFoldersFirst: settings?.showFoldersFirst ?? false,
                                        customOrder: customOrder, sortOption: sortOption,
                                        selectedCategory: .all)
        let visiblePaths = Set(rootApps.prefix(ScanMetrics.priorityIconLoadCount).map(\.path))
        var priorityApps = displayOrder.filter { visiblePaths.contains($0.path) }
        if priorityApps.count < ScanMetrics.priorityIconLoadCount {
            let claimed = Set(priorityApps.map(\.path))
            priorityApps.append(contentsOf: displayOrder.lazy
                .filter { !claimed.contains($0.path) }
                .prefix(ScanMetrics.priorityIconLoadCount - priorityApps.count))
        }
        return priorityApps
    }

    func loadMissingIcons() async {
        let priorityApps = priorityIconLoadOrder()
        let priorityIcons = await IconService.shared.loadMissingIcons(for: priorityApps)
        if !priorityIcons.isEmpty { applyLoadedIcons(priorityIcons) }
        let prioritizedPaths = Set(priorityApps.map(\.path))
        let remainingApps = displayOrder.filter { !prioritizedPaths.contains($0.path) }
        guard !remainingApps.isEmpty else { return }
        // Load remaining apps in chunks, applying each chunk immediately so icons fill progressively
        // instead of appearing in one late pop. Keeping chunk size at 60 (≈3 applies) balances
        // UI updates against the cost of `applyLoadedIcons` (index rebuild + folder re-generation).
        for start in stride(from: 0, to: remainingApps.count, by: ScanMetrics.priorityIconLoadCount) {
            let end = min(start + ScanMetrics.priorityIconLoadCount, remainingApps.count)
            let chunkIcons = await IconService.shared.loadMissingIcons(for: Array(remainingApps[start..<end]))
            if !chunkIcons.isEmpty { applyLoadedIcons(chunkIcons) }
        }
    }

    /// Lands a batch of decoded icons without disturbing anything else.
    ///
    /// Only icons changed, so only icons are touched: the index entries for the batch are patched
    /// rather than the index rebuilt, each affected cell is signalled through its own `IconSlot`,
    /// and a warm `getDisplayedApps` result is patched in place instead of being thrown away.
    /// `dataVersion` deliberately does not move — which apps are shown, and in what order, is
    /// independent of their icons, and bumping it recomputed the whole display (filter, folder
    /// composites, sort) once per batch.
    private func applyLoadedIcons(_ loadedIcons: [(String, NSImage)]) {
        displayOrder = IconService.shared.updateIconsInPlace(for: displayOrder, with: loadedIcons)
        // Duplicate paths carry the same decoded icon, so either wins.
        let iconsByPath = Dictionary(loadedIcons, uniquingKeysWith: { first, _ in first })
        var index = appPathIndex
        for (path, icon) in iconsByPath where index[path] != nil {
            index[path]?.icon = icon
            publishIcon(icon, for: path)
        }
        appPathIndex = index
        let folderIcons = regenerateFolderIcons(changedAppPaths: Set(iconsByPath.keys))
        patchCachedDisplayedIcons(appIcons: iconsByPath, folderIcons: folderIcons)
    }

    /// Regenerates folder composites and pushes each to its tile's `IconSlot`. Every composite
    /// regeneration goes through here, so a folder tile's slot never lags the composite cache.
    @discardableResult
    private func regenerateFolderIcons(changedAppPaths: Set<String>) -> [String: NSImage] {
        let folderIcons = IconService.shared.refreshFolderIcons(
            folders: folders, appPathIndex: appPathIndex, changedAppPaths: changedAppPaths)
        for (folderId, icon) in folderIcons { publishIcon(icon, for: folderId) }
        return folderIcons
    }

    /// Rebuilds one folder's composite after a membership edit and pushes it to its tile's slot
    /// (nil when the folder is now empty, so the tile cannot keep drawing the old thumbnails).
    private func regenerateFolderIcon(folderId: String) {
        guard let folder = folders.first(where: { $0.id == folderId }) else { return }
        publishIcon(IconService.shared.refreshFolderIcon(folder, appPathIndex: appPathIndex), for: folderId)
    }

    /// Carries freshly-loaded icons into a warm `getDisplayedApps` result, so a batch of icons
    /// does not cost a full display recompute. Folder tiles are matched by folder id, real apps
    /// by path.
    private func patchCachedDisplayedIcons(appIcons: [String: NSImage], folderIcons: [String: NSImage]) {
        guard var cached = cachedDisplayedApps else { return }
        var patched = false
        for i in cached.apps.indices {
            let app = cached.apps[i]
            let icon = app.isFolder ? app.folderId.flatMap { folderIcons[$0] } : appIcons[app.path]
            guard let icon else { continue }
            cached.apps[i].icon = icon
            patched = true
        }
        if patched { cachedDisplayedApps = cached }
    }

    /// The observable icon holder for `path`. A path absent from `appPathIndex` (a folder tile,
    /// or an app not scanned yet) gets an empty one, and `AppIconView` falls back to its own
    /// `app.icon`. Never reads an observed property, so calling this from a view body adds no
    /// dependency beyond the slot itself.
    func iconSlot(for path: String) -> IconSlot {
        if let slot = iconSlots[path] { return slot }
        let slot = makeSlot(icon: nil, path: path)
        iconSlots[path] = slot
        return slot
    }

    /// A slot with its badge flags already matching the current sets (via the untracked mirrors).
    private func makeSlot(icon: NSImage?, path: String) -> IconSlot {
        IconSlot(icon: icon,
                 isRunning: runningMirror.contains(path),
                 isRecentlyUpdated: recentlyUpdatedMirror.contains(path))
    }

    /// Writes `keyPath` on the slot of every path whose membership differs between the old and new
    /// sets. A path with no slot yet needs nothing: `makeSlot` reads the sets when it is created.
    private func syncBadge(_ keyPath: ReferenceWritableKeyPath<IconSlot, Bool>, from old: Set<String>, to new: Set<String>) {
        for path in old.symmetricDifference(new) {
            guard let slot = iconSlots[path] else { continue }
            let value = new.contains(path)
            if slot[keyPath: keyPath] != value { slot[keyPath: keyPath] = value }
        }
    }

    /// Pushes `icon` to the cell showing `path`, if any cell has asked for it. Writes only on an
    /// actual change so an unchanged icon never invalidates its cell.
    private func publishIcon(_ icon: NSImage?, for path: String) {
        guard let slot = iconSlots[path], slot.icon !== icon else { return }
        slot.icon = icon
    }

    func refreshCachedIcons() async {
        let currentPaths = Set(displayOrder.map(\.path))
        let appPathIndex = self.appPathIndex
        // Resolved here, on the main actor — the detached task below must not read `NSApp`.
        let appearance = IconAppearance.current

        // Pruning and the stale check share one cache enumeration, both off the main actor
        // (measured at 32 ms warm / 194 ms cold; pruning used to run here first and then
        // enumerate a second time inside the task).
        let staleApps: [Application] = await Task.detached(priority: .utility) {
            let cachedApps = IconCacheManager.shared.pruneDeletedApps(
                currentAppPaths: currentPaths, keepingEntriesFor: appearance)
            // `uniquingKeysWith` rather than `uniqueKeysWithValues`: this list is built from
            // whatever .meta files are on disk, and a duplicate path there must degrade to
            // "refresh it once", never trap the process. Keeping the newer mtime makes a
            // duplicate look as fresh as its freshest entry, so it isn't refreshed forever.
            let cachedByPath: [String: Date] = Dictionary(
                cachedApps.map { ($0.appPath, $0.cachedMtime) },
                uniquingKeysWith: { max($0, $1) }
            )
            var stale: [Application] = []
            for (appPath, cachedMtime) in cachedByPath {
                guard currentPaths.contains(appPath), let app = appPathIndex[appPath] else { continue }
                // Read the bundle's mtime from disk rather than from the in-memory record. The
                // record is written *when an icon is cached*, so comparing it against the .meta
                // file — which stores that same value — compared a number with itself and found
                // nothing stale, ever. This is the comparison the job exists to make, and it is
                // on a background thread precisely so the syscalls are affordable.
                guard let currentMtime = IconCacheManager.shared.currentBundleModificationTime(for: appPath) else {
                    continue // Bundle vanished between the scan and now; pruning will collect it.
                }
                let cachedSec = Int(cachedMtime.timeIntervalSince1970)
                let currentSec = Int(currentMtime.timeIntervalSince1970)
                if cachedSec != currentSec { stale.append(app) }
            }
            return stale
        }.value

        guard !staleApps.isEmpty else { return }
        let refreshedIcons = await IconService.shared.loadMissingIcons(for: staleApps, force: true)
        if !refreshedIcons.isEmpty { applyLoadedIcons(refreshedIcons) }
    }

    private func rebuildAppPathIndex() {
        var index: [String: Application] = [:]
        index.reserveCapacity(displayOrder.count)
        for app in displayOrder { index[app.path] = app }
        appPathIndex = index
        // Keep every indexed path's slot in step with the rebuilt index. Paths no longer indexed
        // are left alone: folder tiles' slots are fed by `publishIcon` from the folder
        // composites, not from here.
        for (path, app) in index {
            if let slot = iconSlots[path] {
                if slot.icon !== app.icon { slot.icon = app.icon }
            } else {
                iconSlots[path] = makeSlot(icon: app.icon, path: path)
            }
        }
    }

    /// Runs recently-updated detection against the current `displayOrder` and pushes the
    /// resulting path set into `recentlyUpdatedPaths` so `AppIconView` can badge apps.
    /// Called after each scan completes (both initial load and refresh). The mtime reads
    /// are batched here rather than in the scanner so the scanner stays pure of stateful
    /// cross-scan tracking — it returns apps with their current mtime, and this method
    /// compares that against the persisted baseline.
    private func updateRecentlyUpdatedBadges() {
        var currentMtimes: [String: Date] = [:]
        for app in displayOrder where !app.isFolder {
            currentMtimes[app.path] = app.installationDate
        }
        RecentlyUpdatedTracker.shared.detectUpdatedApps(currentMtimesByPath: currentMtimes)
        let updated = Set(RecentlyUpdatedTracker.shared.recentlyUpdated.keys)
        if updated != recentlyUpdatedPaths {
            recentlyUpdatedPaths = updated
        }
    }

    func sortedApplications(_ apps: [Application]) -> [Application] {
        ApplicationSorter.sort(apps, by: sortOption, customOrder: customOrder)
    }

    /// Why a refresh is happening. "Always scan" and "rebuild icons" are independent decisions,
    /// and collapsing them into one `force` flag left no way to express the case the filesystem
    /// watcher needs: scan right now, but keep the icons we already decoded.
    enum RefreshReason {
        /// Periodic timer. Skips the scan entirely when no watched directory's mtime moved and
        /// the last scan is recent — the cheap, common case.
        case scheduled
        /// A watched directory changed on disk. Always scans: an app installed into an existing
        /// subdirectory (`/Applications/SomeVendor/Foo.app`) leaves `/Applications`'s own mtime
        /// untouched, so the staleness guard would otherwise skip precisely the install we were
        /// told about. Icons are preserved — nothing about an install invalidates them.
        case fileSystemEvent
        /// The "Refresh Now" button. Always scans, and wipes every cached icon so one that is
        /// rendering wrong gets re-decoded from scratch instead of being carried forward.
        case userRequested

        var bypassesStalenessCheck: Bool { self != .scheduled }
        var rebuildsIcons: Bool { self == .userRequested }
    }

    func refreshDisplayOrder(reason: RefreshReason = .scheduled) async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        let allDirs = currentScanDirectories
        var currentMtimes: [String: Date] = [:]
        for dir in allDirs {
            if let mtime = try? FileManager.default.attributesOfItem(atPath: dir)[.modificationDate] as? Date { currentMtimes[dir] = mtime }
        }
        if !reason.bypassesStalenessCheck, let cache = scanCache {
            let hasChanged = allDirs.contains { currentMtimes[$0] != cache.dirMtimes[$0] }
            if !hasChanged && Date().timeIntervalSince(cache.timestamp) < (settings?.refreshInterval ?? ScanMetrics.refreshIntervalDefault) * 2 { return }
        }
        let (result, freshBundleFileNumbers) = await Task.detached(priority: .utility) {
            let result = ApplicationScanner.shared.scanDirectories(directories: allDirs)
            return (result, Self.readBundleFileNumbers(of: result.apps))
        }.value
        let changedExistingAppPaths = reason == .fileSystemEvent
            ? result.apps.compactMap { scannedApp -> String? in
                guard !scannedApp.isFolder,
                      let existingApp = appPathIndex[scannedApp.path],
                      !existingApp.isFolder,
                      existingApp.installationDate != scannedApp.installationDate else { return nil }
                return scannedApp.path
            }
            : []
        let observedDirectoryScopes = reason == .fileSystemEvent ? pendingIconRefreshScopes : []
        if reason == .fileSystemEvent { pendingIconRefreshScopes.subtract(observedDirectoryScopes) }
        // Directory-only FSEvents are ambiguous: they name a folder, not the app that changed. Of
        // the catalogued apps beneath it, refresh only those whose bundle was swapped for another
        // (new inode), so replacement detection does not depend on the bundle-root timestamp and
        // an install next to them costs them nothing. Scopes survive until a watcher-driven scan
        // consumes them; a scheduled scan may run first.
        let directoryChangedAppPaths = result.apps.compactMap { app -> String? in
            guard !app.isFolder, appPathIndex[app.path]?.isFolder == false,
                  Self.isUnder(app, anyOf: observedDirectoryScopes) else { return nil }
            // No baseline (never recorded) or no current reading: cannot rule a replacement out.
            guard let baseline = bundleFileNumbers[app.path],
                  let current = freshBundleFileNumbers[app.path] else { return app.path }
            return baseline == current ? nil : app.path
        }
        recordBundleFileNumbers(freshBundleFileNumbers, scannedApps: result.apps)
        let targetedIconRefreshPaths = Set(changedExistingAppPaths + directoryChangedAppPaths)
        scanCache = ScanCache(dirMtimes: currentMtimes, timestamp: Date())

        // A rescan that found exactly what is already shown has nothing to apply. Replacing the
        // catalog anyway rebuilt the index, bumped `dataVersion` (re-evaluating `ContentView.body`)
        // and recomputed the display for no visible change. "Refresh Now" is exempt: it exists to
        // rebuild the icons, so it always applies.
        if !reason.rebuildsIcons, Self.catalogsMatch(result.apps, displayOrder) {
            refreshCategoryCounts()   // still ages "Newly Installed" and friends
            await loadMissingIcons()  // still retries any icon that failed to load
            for path in targetedIconRefreshPaths {
                await refreshIconTask(for: path).value
            }
            updateRecentlyUpdatedBadges()   // still ages badges; persists only on a real change
            return
        }

        let freshApps: [Application]
        if reason.rebuildsIcons {
            IconCacheManager.shared.clearAll()
            freshApps = result.apps
        } else {
            // Two entries for one path would mean the same icon twice, so either wins.
            let preservedIcons = Dictionary(
                displayOrder.compactMap { app -> (String, NSImage)? in
                    guard let icon = app.icon else { return nil }
                    return (app.path, icon)
                },
                uniquingKeysWith: { first, _ in first }
            )
            freshApps = IconService.shared.applicationsPreservingLoadedIcons(from: result.apps, loadedIconsByPath: preservedIcons)
        }
        self.displayOrder = self.sortedApplications(freshApps)
        rebuildAppPathIndex()
        dataVersion += 1
        self.updateFilteredApps()
        await self.loadMissingIcons()
        for path in targetedIconRefreshPaths {
            await refreshIconTask(for: path).value
        }
        self.updateRecentApps()
        updateRecentlyUpdatedBadges()
    }

    /// Whether a fresh scan describes the same catalog as the one on screen: the same paths, each
    /// with the same name, modification date, folder-ness and contained apps. Order is ignored —
    /// the live catalog is sorted and a scan is not — and icons are ignored, since a scan has none
    /// and the live apps carry theirs. Any difference at all (including a duplicate path on either
    /// side) counts as changed, so a doubtful comparison errs towards applying the scan.
    nonisolated static func catalogsMatch(_ fresh: [Application], _ current: [Application]) -> Bool {
        guard fresh.count == current.count else { return false }
        var known: [String: Application] = [:]
        known.reserveCapacity(current.count)
        for app in current {
            guard known.updateValue(app, forKey: app.path) == nil else { return false }
        }
        var seen = Set<String>()
        for app in fresh {
            guard seen.insert(app.path).inserted, let existing = known[app.path] else { return false }
            guard existing.name == app.name,
                  existing.installationDate == app.installationDate,
                  existing.isFolder == app.isFolder,
                  existing.containedApps == app.containedApps else { return false }
        }
        return true
    }

    func recordAppLaunch(at path: String) {
        RecentAppsTracker.shared.recordAppLaunch(at: path)
        updateRecentApps()
        dataVersion += 1
        updateFilteredApps()
    }

    func isRecentApp(_ path: String) -> Bool { return _recentApps.contains { $0.path == path } }
    func getRecentApps() -> [Application] { return _recentApps }

    /// Apps for the "Recent" strip: most recently launched first, limited to apps the user can see.
    /// Depends only on launch history and visibility — never on the open folder, search or category
    /// — so the strip reads the same everywhere. Hidden apps are excluded here because `_recentApps`
    /// is built from the full catalog and used to leak them into the strip.
    func recentStripApps(limit: Int) -> [Application] {
        guard limit > 0 else { return [] }
        let visiblePaths = Set(visibleApplications.map(\.path))
        return Array(_recentApps.filter { visiblePaths.contains($0.path) }.prefix(limit))
    }

    /// Recomputes the launch-history lists and tab counts after "Show Recent Apps" is toggled.
    ///
    /// `RecentAppsTracker` starts or stops reporting history the instant the setting changes, but
    /// `_recentApps` and `_mostUsedApps` are snapshots — without this they stay stale until the
    /// next launch or scan, so re-enabling the setting would leave the tabs reading zero.
    func recentAppsAvailabilityChanged() {
        updateRecentApps()
        dataVersion += 1
        updateFilteredApps()
    }

    private func updateRecentApps() {
        let recentPaths = RecentAppsTracker.shared.getRecentPaths()
        _recentApps = recentPaths.compactMap { appPathIndex[$0] }
        updateMostUsedApps()
    }
    private func updateMostUsedApps() {
        let mostUsedPaths = RecentAppsTracker.shared.getMostUsedPaths(limit: ScanMetrics.maxRecentApps)
        _mostUsedApps = mostUsedPaths.compactMap { appPathIndex[$0] }
    }

    static let permanentlyHiddenAppPaths: Set<String> = [
        "/System/Applications/Launchpad.app",
        "/Applications/MacMuster.app",
        "/Applications/Launchie.app",
        "/Applications/Apps.app"
    ]

    func toggleHiddenApp(_ path: String) {
        guard !Self.permanentlyHiddenAppPaths.contains(path) else { return }
        // No cache reset here: the `hiddenAppPaths` observer already bumps `dataVersion` and
        // re-warms the display, and clearing afterwards threw that result away.
        if hiddenAppPaths.contains(path) { hiddenAppPaths.remove(path) } else { hiddenAppPaths.insert(path) }
    }
    func toggleHiddenApp(_ app: Application) { toggleHiddenApp(app.path) }
    func isAppHidden(_ path: String) -> Bool {
        return hiddenAppPaths.contains(path) || Self.permanentlyHiddenAppPaths.contains(path)
    }

    func setSortOption(_ option: ApplicationSorter.SortOption) {
        sortOption = option
        if !customOrder.isEmpty { customOrder.removeAll() }
        displayOrder = sortedApplications(displayOrder)
    }
    func setApplications(_ apps: [Application]) {
        displayOrder = sortedApplications(apps)
        dataVersion += 1
        rebuildAppPathIndex()
        updateRecentApps()
        updateFilteredApps()
    }
    /// Records a new drag order for the apps in `apps`, and only those apps.
    ///
    /// `apps` is deliberately *not* assumed to be the full catalog — unlike `setApplications`,
    /// which this otherwise resembles. Every call site hands this the apps that were on screen
    /// at drop time: the root grid's loose apps + folder icons, or one open folder's contents,
    /// never the whole library. Writing that subset into `displayOrder` — which every other part
    /// of the app (`visibleApplications`, `appPathIndex`, icon-load priority, the Hidden Apps
    /// panel) treats as the complete scanned catalog — used to silently discard every app not on
    /// screen at drop time, until the next rescan rebuilt it. The fix is simply not touching
    /// `displayOrder` here: `getDisplayedApps` already recomputes from `customOrder` against the
    /// untouched full catalog, which is all a reorder needs.
    ///
    /// Builds the new order in a local copy and assigns it once. Writing `customOrder[path]`
    /// per app fired the property's observer — a `dataVersion` bump plus a full-dictionary encode
    /// and `UserDefaults` write — once per app on screen, stalling each drop for tens to hundreds
    /// of milliseconds on a large grid. The single assignment runs the observer exactly once,
    /// which covers both the `dataVersion` bump and the persist.
    func updateCustomOrder(from apps: [Application]) {
        var updated = customOrder
        for (index, app) in apps.enumerated() { updated[app.path] = index }
        customOrder = updated
        updateFilteredApps()
    }

    func removeCustomDirectory(_ path: String) {
        customDirectories.removeAll { $0 == path }
        if let url = activeSecurityScopedURLs.removeValue(forKey: path) { url.stopAccessingSecurityScopedResource() }
        if customDirectoryBookmarks.removeValue(forKey: path) != nil { PreferencesStore.shared.saveCustomDirectoryBookmarks(customDirectoryBookmarks) }
        // The rescan is driven by `allScanDirectories`'s observer, which the mutation above trips.
    }
    /// Removes several directories with one write to each observed property (one rescan, one
    /// persist), instead of N× `removeCustomDirectory` each tripping `didSet`.
    func removeCustomDirectories(_ paths: [String]) {
        let doomed = Set(paths)
        guard !doomed.isEmpty else { return }
        for path in doomed {
            if let url = activeSecurityScopedURLs.removeValue(forKey: path) { url.stopAccessingSecurityScopedResource() }
        }
        var bookmarks = customDirectoryBookmarks
        let hadBookmark = doomed.contains { bookmarks.removeValue(forKey: $0) != nil }
        customDirectories = customDirectories.filter { !doomed.contains($0) }
        if hadBookmark {
            customDirectoryBookmarks = bookmarks
            PreferencesStore.shared.saveCustomDirectoryBookmarks(bookmarks)
        }
    }
    func addCustomDirectory(_ path: String, bookmarkData: Data? = nil) {
        guard ApplicationScanner.isValidCustomDirectory(path), !customDirectories.contains(path) else { return }
        customDirectories.append(path)
        if let bookmarkData { customDirectoryBookmarks[path] = bookmarkData; PreferencesStore.shared.saveCustomDirectoryBookmarks(customDirectoryBookmarks) }
    }

    /// The catalog with permanently-hidden and user-hidden apps filtered out.
    ///
    /// Deliberately **not** cached (a cache used to sit here): the work is one linear pass over
    /// `displayOrder` with O(1) set lookups, and it only runs on a `getDisplayedApps` cache miss
    /// or a handful of model mutations — never per icon. The cache it replaced retained a second
    /// full-array copy of the library (each entry carrying its `NSImage`) purely to skip that
    /// pass, which is a poor trade for the memory it held. Correctness is keyed on `dataVersion`,
    /// which `hiddenAppPaths` and `showHiddenApps` (via `AppModel`) both bump, so nothing needs
    /// the extra invalidation the cache demanded either.
    var visibleApplications: [Application] {
        displayOrder.filter(isVisible)
    }

    /// Whether `visibleApplications` would be non-empty, without building it. `ContentView.body`
    /// asks only this, and it runs on every body evaluation; copying the whole catalog to test
    /// `isEmpty` is O(n), while this stops at the first visible app.
    var hasVisibleApplications: Bool {
        displayOrder.contains(where: isVisible)
    }

    private func isVisible(_ app: Application) -> Bool {
        guard !Self.permanentlyHiddenAppPaths.contains(app.path) else { return false }
        if settings?.showHiddenApps ?? false { return true }
        return !hiddenAppPaths.contains(app.path)
    }

    func getFolderApplication(_ folder: AppFolder) -> Application {
        let containedApps = folder.appPaths.compactMap { appPathIndex[$0] }
        var app = FolderStore.shared.getFolderApplication(folder, containedApps: containedApps, displayCount: folder.appPaths.count)
        app.icon = IconService.shared.generateFolderIcon(containedApps, for: folder.id)
        return app
    }

    static var defaultScanDirectories: [String] { ApplicationScanner.defaultScanDirectories }

    @discardableResult
    func createFolder(name: String, appPaths: [String]) -> AppFolder? {
        guard currentFolderId == nil else { return nil }
        let folder = FolderStore.shared.createFolder(name: name, appPaths: appPaths)
        folders = FolderStore.shared.folders
        rebuildAppPathIndex()
        cachedDisplayedApps = nil
        return folder
    }
    func deleteFolder(folderId: String) {
        FolderStore.shared.deleteFolder(folderId: folderId)
        folders = FolderStore.shared.folders
        // Otherwise the user is stranded in an empty view of a folder that no longer exists, and
        // the dangling id is persisted across relaunches.
        if currentFolderId == folderId { currentFolderId = nil }
        rebuildAppPathIndex()
        cachedDisplayedApps = nil
    }
    func renameFolder(folderId: String, newName: String) {
        FolderStore.shared.renameFolder(folderId: folderId, newName: newName)
        folders = FolderStore.shared.folders
        invalidateFolderDisplay()
    }
    func addAppToFolder(_ appPath: String, folderId: String) {
        FolderStore.shared.addAppToFolder(appPath, folderId: folderId)
        folders = FolderStore.shared.folders
        rebuildAppPathIndex()
        cachedDisplayedApps = nil
        regenerateFolderIcon(folderId: folderId)
    }
    func removeAppFromFolder(_ appPath: String, folderId: String) {
        FolderStore.shared.removeAppFromFolder(appPath, folderId: folderId)
        folders = FolderStore.shared.folders
        rebuildAppPathIndex()
        cachedDisplayedApps = nil
        regenerateFolderIcon(folderId: folderId)
        if folderId == currentFolderId && currentFolder?.appPaths.isEmpty ?? true { currentFolderId = nil }
    }
    func moveAppInFolder(_ appPath: String, from folderId: String, to toFolderId: String) {
        FolderStore.shared.moveAppInFolder(appPath, from: folderId, to: toFolderId)
        folders = FolderStore.shared.folders
        invalidateFolderDisplay()
        regenerateFolderIcon(folderId: folderId)
        regenerateFolderIcon(folderId: toFolderId)
        if folderId == currentFolderId && currentFolder?.appPaths.isEmpty ?? true { currentFolderId = nil }
    }

    /// Discards the cached display after a folder edit that `addAppToFolder`/`removeAppFromFolder`
    /// don't cover. `folders`' observer does not bump `dataVersion`, so without this a move or
    /// rename left the grid (BUG-11: an app moved out of the open folder stayed on screen) and the
    /// folder tile's name stale until something unrelated invalidated the cache.
    private func invalidateFolderDisplay() {
        dataVersion += 1
        rebuildAppPathIndex()
        cachedDisplayedApps = nil
    }
    func moveAppToRoot(_ appPath: String, folderId: String) {
        removeAppFromFolder(appPath, folderId: folderId)
    }
    func openFolder(_ folderId: String) {
        currentFolderId = folderId  // the observer persists it
        rebuildAppPathIndex()
        cachedDisplayedApps = nil
    }
    func closeFolder() {
        currentFolderId = nil  // the observer persists it
        rebuildAppPathIndex()
        cachedDisplayedApps = nil
    }

    var currentFolder: AppFolder? {
        guard let folderId = currentFolderId else { return nil }
        return folders.first { $0.id == folderId }
    }

    func appsInFolder(for folderId: String) -> [Application] {
        let effectiveHiddenPaths: Set<String> = (settings?.showHiddenApps ?? false) ? [] : hiddenAppPaths
        let apps = FolderStore.shared.appsInFolder(for: folderId, appPathIndex: appPathIndex, hiddenAppPaths: effectiveHiddenPaths, customOrder: customOrder, sortOption: sortOption)
        return apps.filter { !Self.permanentlyHiddenAppPaths.contains($0.path) }
    }

    // MARK: - Smart Folders Wizard

    /// Whether `app` is a candidate the Smart Folders Wizard may classify: a real (non-folder)
    /// `.app` that is not hidden (permanently or by the user), still present in the index, not
    /// already in any folder, and not a system app. Defined once and reused both to build the
    /// candidate list and to re-validate a plan at apply time, so the two can never disagree.
    ///
    /// Reads only main-actor state (`hiddenAppPaths`, `folders`, `appPathIndex`, `getCategory`), so
    /// it lives on the main actor; the wizard reduces the result to plain `SmartFolderCandidate`
    /// values before any background work.
    func isSmartFolderCandidate(_ app: Application) -> Bool {
        guard !app.isFolder, app.path.hasSuffix(".app") else { return false }
        guard !Self.permanentlyHiddenAppPaths.contains(app.path),
              !hiddenAppPaths.contains(app.path) else { return false }
        guard appPathIndex[app.path] != nil else { return false }
        guard !allFolderMemberPaths.contains(app.path) else { return false }
        guard getCategory(for: app) != .system else { return false }
        return true
    }

    /// Every path that is a member of any folder, cached and invalidated by `folders`'s observer.
    private var allFolderMemberPaths: Set<String> {
        if let cached = cachedAppsInAnyFolder { return cached }
        let set = folders.reduce(into: Set<String>()) { $0.formUnion($1.appPaths) }
        cachedAppsInAnyFolder = set
        return set
    }

    /// Applies a classification plan in one batch, re-validating it against the live state at apply
    /// time (the wizard does not block the app, so a rescan, drag, hide, or folder deletion can
    /// happen between preview and apply). Returns an undo token, or nil when nothing changed — in
    /// which case no folder is closed, no `dataVersion` bump happens, and nothing is persisted.
    ///
    /// Bump accounting: no-op → 0 (an open folder stays open); applied with no folder open → 1;
    /// applied with a folder open → 2 (close + apply). The single `folders` assignment pushes to
    /// `FolderStore` via its observer, so there is exactly one persist.
    @discardableResult
    func applySmartFolderBatch(_ plan: SmartFolderPlan, allowCreatingFolders: Bool) -> SmartFolderUndoToken? {
        // 1. Re-validate every candidate against the live state.
        var revalidated: [SmartFolderCategory: [SmartFolderCandidate]] = [:]
        for (category, candidates) in plan.assignments {
            let valid = candidates.filter { candidate in
                guard let app = appPathIndex[candidate.path] else { return false }
                return isSmartFolderCandidate(app)
            }
            if !valid.isEmpty { revalidated[category] = valid }
        }

        // 2. Build the new folders array, tracking every change for the undo token. Categories are
        //    processed in a stable order so the resulting folder array is deterministic.
        var newFolders = folders
        var addedPathsByFolder: [String: [String]] = [:]
        var createdFolderIds = Set<String>()
        var stampedKeysByFolder: [String: String] = [:]
        let now = Date()

        for (category, candidates) in revalidated.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            // Resolve the target folder by key first, then by display name.
            var targetIndex = newFolders.firstIndex { $0.smartCategoryKey == category.rawValue }
                ?? newFolders.firstIndex { $0.name == category.displayName }

            if targetIndex == nil {
                // Create only when allowed and there is at least one app to put in it.
                guard allowCreatingFolders else { continue }
                let created = AppFolder(name: category.displayName, appPaths: [], smartCategoryKey: category.rawValue)
                newFolders.append(created)
                targetIndex = newFolders.count - 1
                createdFolderIds.insert(created.id)
            }
            guard let index = targetIndex else { continue }

            var folder = newFolders[index]
            let existing = Set(folder.appPaths)
            var added: [String] = []
            for candidate in candidates where !existing.contains(candidate.path) {
                folder.appPaths.append(candidate.path)
                added.append(candidate.path)
            }

            var changed = false
            if !added.isEmpty {
                addedPathsByFolder[folder.id, default: []].append(contentsOf: added)
                changed = true
            }
            // Stamp the key when reusing a folder that didn't carry one, so later renames still match.
            if folder.smartCategoryKey != category.rawValue {
                folder.smartCategoryKey = category.rawValue
                stampedKeysByFolder[folder.id] = category.rawValue
                changed = true
            }
            if changed {
                folder.modifiedAt = now
                newFolders[index] = folder
            }
        }

        // 3. No-op: return before touching any state — no folder close, no bump, no persist.
        guard !addedPathsByFolder.isEmpty || !createdFolderIds.isEmpty || !stampedKeysByFolder.isEmpty else {
            return nil
        }

        let token = SmartFolderUndoToken(
            preApply: folders,
            postApply: newFolders,
            addedPathsByFolder: addedPathsByFolder,
            createdFolderIds: createdFolderIds,
            stampedKeysByFolder: stampedKeysByFolder)

        // 4. Close an open folder first (its observer bumps dataVersion once), then apply in a
        //    single assignment. Re-validation and folder resolution above don't depend on
        //    currentFolderId, so closing after them is safe.
        if currentFolderId != nil { closeFolder() }
        folders = newFolders
        dataVersion += 1
        cachedDisplayedApps = nil
        rebuildAppPathIndex()
        updateFilteredApps()
        regenerateFolderIcons(changedAppPaths: token.assignedPaths)

        return token
    }

    /// Reverts a previously applied batch. If the folders are unchanged since the apply, the
    /// pre-apply snapshot is restored wholesale; otherwise only what this batch did is reverted
    /// (added paths removed, now-empty created folders deleted, stamped keys cleared), so edits the
    /// user made in between are preserved.
    ///
    /// Bump accounting mirrors `applySmartFolderBatch`: 1 normally, 2 when the undo deletes the
    /// currently open folder and so has to close it.
    func undoSmartFolderBatch(_ token: SmartFolderUndoToken) {
        let unchangedSinceApply = sameFolderSequence(folders, token.postApply)
        var reverted: [AppFolder]

        if unchangedSinceApply {
            reverted = token.preApply
        } else {
            // Surgical: start from the current folders and undo only this batch's changes.
            reverted = folders
            for (folderId, addedPaths) in token.addedPathsByFolder {
                guard let index = reverted.firstIndex(where: { $0.id == folderId }) else { continue }
                let added = Set(addedPaths)
                let before = reverted[index].appPaths
                let after = before.filter { !added.contains($0) }
                guard after.count != before.count else { continue }
                reverted[index].appPaths = after
                reverted[index].modifiedAt = Date()
            }
            for (folderId, key) in token.stampedKeysByFolder {
                guard let index = reverted.firstIndex(where: { $0.id == folderId }),
                      reverted[index].smartCategoryKey == key else { continue }
                reverted[index].smartCategoryKey = nil
            }
            reverted.removeAll { token.createdFolderIds.contains($0.id) && $0.appPaths.isEmpty }
        }

        // Nothing left to undo.
        guard !sameFolderSequence(reverted, folders) else { return }

        // If the open folder is one this undo deletes, close it first.
        if let current = currentFolderId, !reverted.contains(where: { $0.id == current }) {
            closeFolder()
        }

        folders = reverted
        dataVersion += 1
        cachedDisplayedApps = nil
        rebuildAppPathIndex()
        updateFilteredApps()
        // Regenerate all folder composites: a removal leaves the removed paths out of a folder's
        // current membership, so the "member is in changedAppPaths" fast path would skip exactly the
        // folders that lost icons. Undo is rare, so regenerating all (few) folders is the correct,
        // simple choice.
        regenerateFolderIcons(changedAppPaths: [])
    }

    /// Whether two folder arrays describe the same folders in the same order by content (not just
    /// `id`), so a membership-only edit is detected even though `==` would miss it.
    private func sameFolderSequence(_ lhs: [AppFolder], _ rhs: [AppFolder]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where !a.hasSameContent(as: b) { return false }
        return true
    }
}

/// Everything `undoSmartFolderBatch` needs to reverse one `applySmartFolderBatch`. Held by the
/// wizard panel and discarded when it closes.
struct SmartFolderUndoToken: Sendable {
    let preApply: [AppFolder]
    let postApply: [AppFolder]
    /// folderId → the paths this batch added to that folder.
    let addedPathsByFolder: [String: [String]]
    /// Folders this batch created.
    let createdFolderIds: Set<String>
    /// folderId → the `smartCategoryKey` this batch stamped onto a folder that didn't have one.
    let stampedKeysByFolder: [String: String]

    /// Every path this batch assigned, regardless of folder — for scoped icon regeneration on apply.
    var assignedPaths: Set<String> {
        Set(addedPathsByFolder.values.flatMap { $0 })
    }
}
