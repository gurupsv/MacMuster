import Foundation
import AppKit
import CryptoKit
import UniformTypeIdentifiers

/// Handles backup export and restore of MacMuster library state (folders, ordering, icons, settings).
@MainActor
final class BackupManager {
    static let shared = BackupManager()
    private init() {}

    // MARK: - Archive Types

    /// On-disk container. The checksum covers `payload`'s bytes **exactly as written**, so
    /// verification never has to re-encode the archive to check it.
    ///
    /// That indirection is the whole point. The previous design stored the digest *inside* the
    /// archive and hashed the whole file, which cannot work: the digest would have to cover itself.
    /// Re-encoding the decoded archive to work around that is no fix either, because the encoding
    /// is not byte-stable across processes — `hiddenAppPaths` is a `Set<String>`, and a Set encodes
    /// to a JSON array in iteration order, which depends on per-process hash seeding.
    /// Hashing an opaque byte blob sidesteps both problems.
    struct BackupFile: Codable {
        let checksum: String
        let payload: Data
    }

    struct BackupArchive: Codable {
        let schemaVersion: Int
        /// Legacy field, retained only so archives written by older builds still decode.
        /// Integrity is now carried by `BackupFile.checksum` over the payload bytes; nothing
        /// reads this. Always written as "".
        var checksum: String
        let appFolders: [AppFolder]
        let customOrder: [String: Int]
        let hiddenAppPaths: Set<String>
        let sortOption: String
        let iconSize: String
        let showFoldersFirst: Bool
        let refreshInterval: Double
        let currentFolderId: String?
        let customDirectories: [String]
        let glowEnabled: Bool
        let glowColor: String
        let glowIntensity: Double
        let glowWidth: Double
        let fontFamily: String
        let fontSize: Double
        let fontWeight: String
        let pressFeedbackEnabled: Bool
        let recentAppsEnabled: Bool
        let overlayOpacity: Double
        let showInDock: Bool
        let launchAnimationDirection: String
        let launchAnimationEnabled: Bool
        let presentationMode: String
        let tintColor: String
        let tintStrength: Double
        let showHiddenApps: Bool
        let launchMode: String
        // Added after schema v2 shipped: optional so older archives, which lack these keys,
        // still decode. Nil on restore leaves the current value untouched.
        let glassStyle: String?
        let simpleGlass: Bool?
        let scrollEdgeEffect: Bool?
        let globalHotkeyEnabled: Bool?
        let hotkeyKeyCode: Int?
        let hotkeyModifiers: Int?
        let hotCornerEnabled: Bool?
        let hotCorner: String?
        // Schema v2: recently-updated badge state. The mtime baseline (`knownBundleMtimes`)
        // is long-lived; the badge membership (`recentlyUpdatedPaths`) is age-evicted. Both
        // round-trip so a restored backup continues badging apps that updated just before
        // the backup was taken, and measures future deltas against the backed-up baseline.
        // Optional because schema v1 archives (1.0.1–1.0.2) predate them; nil restores as empty.
        let knownBundleMtimes: [String: Date]?
        let recentlyUpdatedPaths: [String: Date]?
        let icons: IconPack

        init(
            schemaVersion: Int = 2,
            checksum: String = "", // computed at export time; empty on import from older schemas
            appFolders: [AppFolder],
            customOrder: [String: Int],
            hiddenAppPaths: Set<String>,
            sortOption: String,
            iconSize: String,
            showFoldersFirst: Bool,
            refreshInterval: Double,
            currentFolderId: String?,
            customDirectories: [String],
            glowEnabled: Bool,
            glowColor: String,
            glowIntensity: Double,
            glowWidth: Double,
            fontFamily: String,
            fontSize: Double,
            fontWeight: String,
            pressFeedbackEnabled: Bool,
            recentAppsEnabled: Bool,
            overlayOpacity: Double,
            showInDock: Bool,
            launchAnimationDirection: String = "zoomOut",
            launchAnimationEnabled: Bool = true,
            presentationMode: String = "Glass",
            tintColor: String = "#0000FF",
            tintStrength: Double = 0.0,
            showHiddenApps: Bool = false,
            launchMode: String = "Window",
            glassStyle: String? = nil,
            simpleGlass: Bool? = nil,
            scrollEdgeEffect: Bool? = nil,
            globalHotkeyEnabled: Bool? = nil,
            hotkeyKeyCode: Int? = nil,
            hotkeyModifiers: Int? = nil,
            hotCornerEnabled: Bool? = nil,
            hotCorner: String? = nil,
            knownBundleMtimes: [String: Date] = [:],
            recentlyUpdatedPaths: [String: Date] = [:],
            icons: IconPack
        ) {
            self.schemaVersion = schemaVersion
            self.checksum = checksum
            self.appFolders = appFolders
            self.customOrder = customOrder
            self.hiddenAppPaths = hiddenAppPaths
            self.sortOption = sortOption
            self.iconSize = iconSize
            self.showFoldersFirst = showFoldersFirst
            self.refreshInterval = refreshInterval
            self.currentFolderId = currentFolderId
            self.customDirectories = customDirectories
            self.glowEnabled = glowEnabled
            self.glowColor = glowColor
            self.glowIntensity = glowIntensity
            self.glowWidth = glowWidth
            self.fontFamily = fontFamily
            self.fontSize = fontSize
            self.fontWeight = fontWeight
            self.pressFeedbackEnabled = pressFeedbackEnabled
            self.recentAppsEnabled = recentAppsEnabled
            self.overlayOpacity = overlayOpacity
            self.showInDock = showInDock
            self.launchAnimationDirection = launchAnimationDirection
            self.launchAnimationEnabled = launchAnimationEnabled
            self.presentationMode = presentationMode
            self.tintColor = tintColor
            self.tintStrength = tintStrength
            self.showHiddenApps = showHiddenApps
            self.launchMode = launchMode
            self.glassStyle = glassStyle
            self.simpleGlass = simpleGlass
            self.scrollEdgeEffect = scrollEdgeEffect
            self.globalHotkeyEnabled = globalHotkeyEnabled
            self.hotkeyKeyCode = hotkeyKeyCode
            self.hotkeyModifiers = hotkeyModifiers
            self.hotCornerEnabled = hotCornerEnabled
            self.hotCorner = hotCorner
            self.knownBundleMtimes = knownBundleMtimes
            self.recentlyUpdatedPaths = recentlyUpdatedPaths
            self.icons = icons
        }
    }

    struct IconPack: Codable {
        let entries: [String: Data]

        init(entries: [String: Data]) {
            self.entries = entries
        }
    }

    // MARK: - Restore Preview

    struct BackupPreview {
        let archive: BackupArchive
        let validAppPaths: Set<String>
        let missingAppPaths: Set<String>
        let folderCount: Int
        let appCount: Int

        init(archive: BackupArchive, validAppPaths: Set<String>, missingAppPaths: Set<String>) {
            self.archive = archive
            self.validAppPaths = validAppPaths
            self.missingAppPaths = missingAppPaths
            self.folderCount = archive.appFolders.count
            self.appCount = validAppPaths.count + archive.appFolders.flatMap { $0.appPaths }.count
        }
    }

    // MARK: - Export

    /// Prompts for a destination and writes a backup there.
    ///
    /// Only the save panel and the preference reads run on the main actor. Reading the icon
    /// pack (every cached bitmap and sidecar), encoding it (~25 MB of base64 JSON), hashing and
    /// writing all run off it — together they froze the UI for about half a second.
    /// Cancelling the save panel and failing to write are different outcomes: only the second
    /// deserves an alert.
    enum ExportResult {
        case saved(URL)
        case cancelled
        case failed
    }

    func export() async -> ExportResult {
        let jsonType = UniformTypeIdentifiers.UTType.json

        let panel = NSSavePanel()
        panel.allowedContentTypes = [jsonType]
        panel.prompt = String(localized: "Save")
        panel.title = String(localized: "Export MacMuster Backup")
        panel.nameFieldStringValue = "MacMuster-Backup.json"

        guard SystemUIGuard.allows("backup save panel"),
              panel.runModal() == .OK, let url = panel.url else { return .cancelled }

        let archive = await currentArchive(includingIcons: true)
        return await Self.write(archive, to: url) ? .saved(url) : .failed
    }

    /// The live library state as an archive. Preference reads run here on the main actor; the icon
    /// pack (every cached bitmap and sidecar) is read off it. A pre-restore snapshot leaves the
    /// icons out: they are regenerated from the bundles, and they are ~25 MB of the file.
    func currentArchive(includingIcons: Bool) async -> BackupArchive {
        let folders = FolderStore.shared.folders
        let customOrder = PreferencesStore.shared.loadCustomOrder() ?? [:]
        let hiddenAppPaths = PreferencesStore.shared.loadHiddenApps() ?? Set<String>()
        let sortOption = PreferencesStore.shared.loadSortOption() ?? ApplicationSorter.SortOption.name.rawValue
        let iconSize = PreferencesStore.shared.loadIconSize() ?? IconSize.medium.rawValue
        let showFoldersFirst = PreferencesStore.shared.loadShowFoldersFirst()
        let refreshInterval = PreferencesStore.shared.loadRefreshInterval() ?? ScanMetrics.refreshIntervalDefault
        let currentFolderId = PreferencesStore.shared.loadCurrentFolderId()
        let customDirectories = PreferencesStore.shared.loadCustomDirectories() ?? []

        // Glow settings
        let glowEnabled = PreferencesStore.shared.loadGlowEnabled()
        let glowColor = PreferencesStore.shared.loadGlowColor() ?? "#ffffff"
        let glowIntensity = PreferencesStore.shared.loadGlowIntensity() ?? GlowMetrics.glowIntensityDefault
        let glowWidth = PreferencesStore.shared.loadGlowWidth() ?? GlowMetrics.glowWidthDefault

        // Font settings
        let fontFamily = PreferencesStore.shared.loadFontFamily() ?? "System"
        let fontSize = PreferencesStore.shared.loadFontSize() ?? 14.0
        let fontWeight = PreferencesStore.shared.loadFontWeight() ?? "Regular"

        // Other settings
        let pressFeedbackEnabled = PreferencesStore.shared.loadPressFeedbackEnabled()
        let recentAppsEnabled = PreferencesStore.shared.loadRecentAppsEnabled()
        let overlayOpacity = PreferencesStore.shared.loadOverlayOpacity() ?? GlowMetrics.overlayOpacityDefault
        let showInDock = PreferencesStore.shared.loadShowInDock()

        // Previously-missing settings (Bug #4)
        let launchAnimationDirection = PreferencesStore.shared.loadLaunchAnimationDirection() ?? "zoomOut"
        let launchAnimationEnabled = PreferencesStore.shared.loadLaunchAnimationEnabled()
        let presentationMode = PreferencesStore.shared.loadPresentationMode() ?? "Glass"
        let tintColor = PreferencesStore.shared.loadTintColor() ?? "#0000FF"
        let tintStrength = PreferencesStore.shared.loadTintStrength() ?? 0.0
        let showHiddenApps = PreferencesStore.shared.loadShowHiddenApps()
        let launchMode = PreferencesStore.shared.loadLaunchMode() ?? "Window"

        // Schema v2: recently-updated badge state. Backed up so a restored backup continues
        // badging apps that updated just before the backup was taken, and so the mtime baseline
        // survives a restore-and-rescan without re-badging every app as updated.
        let knownBundleMtimes = PreferencesStore.shared.loadKnownBundleMtimes() ?? [:]
        let recentlyUpdatedPaths = PreferencesStore.shared.loadRecentlyUpdatedPaths() ?? [:]

        // Icon pack — read PNGs from disk cache and encode as base64 Data
        let iconEntries = includingIcons
            ? await Task.detached(priority: .userInitiated) { Self.readIconPack() }.value
            : [:]

        return BackupArchive(
            schemaVersion: 2,
            checksum: "", // legacy field; integrity lives on the BackupFile container
            appFolders: folders,
            customOrder: customOrder,
            hiddenAppPaths: hiddenAppPaths,
            sortOption: sortOption,
            iconSize: iconSize,
            showFoldersFirst: showFoldersFirst,
            refreshInterval: refreshInterval,
            currentFolderId: currentFolderId,
            customDirectories: customDirectories,
            glowEnabled: glowEnabled,
            glowColor: glowColor,
            glowIntensity: glowIntensity,
            glowWidth: glowWidth,
            fontFamily: fontFamily,
            fontSize: fontSize,
            fontWeight: fontWeight,
            pressFeedbackEnabled: pressFeedbackEnabled,
            recentAppsEnabled: recentAppsEnabled,
            overlayOpacity: overlayOpacity,
            showInDock: showInDock,
            launchAnimationDirection: launchAnimationDirection,
            launchAnimationEnabled: launchAnimationEnabled,
            presentationMode: presentationMode,
            tintColor: tintColor,
            tintStrength: tintStrength,
            showHiddenApps: showHiddenApps,
            launchMode: launchMode,
            glassStyle: PreferencesStore.shared.loadGlassStyle() ?? SettingsAppearance.GlassStyle.classic.rawValue,
            simpleGlass: PreferencesStore.shared.loadSimpleGlass(),
            scrollEdgeEffect: PreferencesStore.shared.loadScrollEdgeEffect(),
            globalHotkeyEnabled: PreferencesStore.shared.loadGlobalHotkeyEnabled(),
            hotkeyKeyCode: PreferencesStore.shared.loadHotkeyKeyCode() ?? ActivationMetrics.defaultHotkeyKeyCode,
            hotkeyModifiers: PreferencesStore.shared.loadHotkeyModifiers() ?? ActivationMetrics.defaultHotkeyModifiers,
            hotCornerEnabled: PreferencesStore.shared.loadHotCornerEnabled(),
            hotCorner: PreferencesStore.shared.loadHotCorner() ?? HotCorner.topRight.rawValue,
            knownBundleMtimes: knownBundleMtimes,
            recentlyUpdatedPaths: recentlyUpdatedPaths,
            icons: IconPack(entries: iconEntries)
        )
    }

    /// Encodes and writes `archive` off the main actor. False when either step fails.
    nonisolated static func write(_ archive: BackupArchive, to url: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                try encodeArchive(archive).write(to: url, options: .atomic)
                return true
            } catch {
                return false
            }
        }.value
    }

    // MARK: - Pre-Restore Snapshot

    /// Where pre-restore snapshots go: `~/Library/Application Support/MacMuster/Pre-Restore Backups`.
    nonisolated static var preRestoreSnapshotDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("MacMuster/Pre-Restore Backups", isDirectory: true)
    }

    nonisolated static let preRestoreSnapshotPrefix = "MacMuster-PreRestore-"

    /// Saves the current setup before a restore or import replaces it, and returns where. A restore
    /// overwrites every folder and setting with no undo, so callers must not apply one when this
    /// returns nil: refusing the restore is the safe failure, losing the user's setup is not.
    func savePreRestoreSnapshot() async -> URL? {
        guard let directory = Self.preRestoreSnapshotDirectory else { return nil }
        let archive = await currentArchive(includingIcons: false)
        return await Task.detached(priority: .userInitiated) {
            Self.writeSnapshot(archive, in: directory, at: Date(), keeping: BackupMetrics.maxPreRestoreSnapshots)
        }.value
    }

    /// Writes `archive` as a timestamped backup file in `directory`, then deletes the oldest
    /// snapshots beyond `keeping`. The file is an ordinary backup, restorable from the menu.
    /// Split out with its inputs explicit so tests can drive it against a temporary directory.
    nonisolated static func writeSnapshot(_ archive: BackupArchive, in directory: URL, at date: Date, keeping: Int) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        // The timestamp sorts by name; the suffix keeps two snapshots in one second apart.
        let name = preRestoreSnapshotPrefix + formatter.string(from: date) + "-"
            + UUID().uuidString.prefix(8) + ".json"
        let url = directory.appendingPathComponent(name, isDirectory: false)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encodeArchive(archive).write(to: url, options: .atomic)
        } catch {
            return nil
        }
        pruneSnapshots(in: directory, keeping: keeping)
        return url
    }

    nonisolated private static func pruneSnapshots(in directory: URL, keeping: Int) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let snapshots = names
            .filter { $0.hasPrefix(preRestoreSnapshotPrefix) && $0.hasSuffix(".json") }
            .sorted()
        for name in snapshots.dropLast(max(keeping, 1)) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name, isDirectory: false))
        }
    }

    // MARK: - Restore Disclosure

    /// What applying `preview` replaces or adds, for the restore preview. Reads the live settings
    /// so it only names scan folders the restore would newly add. (A restore never turns the hot
    /// corner or hotkey on, so neither needs disclosing.)
    func restoreChanges(for preview: BackupPreview) -> [RestorePreviewChange] {
        Self.restoreChanges(
            for: preview.archive,
            currentCustomDirectories: PreferencesStore.shared.loadCustomDirectories() ?? []
        )
    }

    nonisolated static func restoreChanges(
        for archive: BackupArchive,
        currentCustomDirectories: [String]
    ) -> [RestorePreviewChange] {
        var changes: [RestorePreviewChange] = [.folders, .hiddenApps, .settings]
        if !archive.icons.entries.isEmpty { changes.append(.icons) }
        let added = archive.customDirectories.filter {
            ApplicationScanner.isValidCustomDirectory($0) && !currentCustomDirectories.contains($0)
        }
        if !added.isEmpty { changes.append(.addsScanFolders(added)) }
        return changes
    }

    // MARK: - Encoding / Decoding

    /// Encodes `archive` into the on-disk `BackupFile` container, checksum included.
    /// Split out from `export()` (which is gated behind an `NSSavePanel`) so the integrity
    /// round-trip is reachable from tests.
    nonisolated static func encodeArchive(_ archive: BackupArchive) throws -> Data {
        let payload = try JSONEncoder().encode(archive)
        let file = BackupFile(checksum: sha256Hex(payload), payload: payload)
        return try JSONEncoder().encode(file)
    }

    /// Decodes archive bytes, verifying integrity when the container carries a checksum.
    /// Returns nil when the data is not a backup at all, or when verification fails.
    ///
    /// Falls back to decoding a bare `BackupArchive` for archives written before the container
    /// existed. Those carry no usable checksum — the old scheme never produced a verifiable one —
    /// so they are accepted unverified rather than rejected outright.
    nonisolated static func decodeArchive(from data: Data) -> BackupArchive? {
        if let file = try? JSONDecoder().decode(BackupFile.self, from: data) {
            guard sha256Hex(file.payload) == file.checksum else {
                return nil // Corrupted or truncated in transit.
            }
            return try? JSONDecoder().decode(BackupArchive.self, from: file.payload)
        }
        return try? JSONDecoder().decode(BackupArchive.self, from: data)
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).hexString
    }

    // MARK: - Restore

    /// Reads, verifies and decodes the backup at `url`, and checks its app paths against disk.
    /// All of it runs off the main actor: the read, checksum and decode of a full backup cost
    /// close to 100 ms.
    func restore(from url: URL) async -> BackupPreview? {
        await Task.detached(priority: .userInitiated) { Self.makePreview(from: url) }.value
    }

    /// Whether a decoded archive's cardinalities are plausible (SEC-7). The decoder cannot bound
    /// these, and each one drives work later: a stat per folder member in `makePreview`, a file per
    /// icon-pack entry in `restoreIconPack`.
    nonisolated static func withinImportLimits(_ archive: BackupArchive) -> Bool {
        archive.appFolders.count <= ImportLimits.maxFolders
            && archive.appFolders.reduce(0, { $0 + $1.appPaths.count }) <= ImportLimits.maxAppPaths
            && archive.hiddenAppPaths.count <= ImportLimits.maxAppPaths
            && archive.customOrder.count <= ImportLimits.maxAppPaths
            && (archive.knownBundleMtimes?.count ?? 0) <= ImportLimits.maxAppPaths
            && (archive.recentlyUpdatedPaths?.count ?? 0) <= ImportLimits.maxAppPaths
            && archive.icons.entries.count <= ImportLimits.maxIconPackEntries
            && archive.icons.entries.values.reduce(0, { $0 + $1.count }) <= ImportLimits.maxIconPackBytes
    }

    nonisolated private static func makePreview(from url: URL) -> BackupPreview? {
        guard let data = BoundedFileReader.read(url, maxBytes: ImportLimits.maxFileBytes),
              let archive = decodeArchive(from: data),
              withinImportLimits(archive) else {
            return nil // Not a backup, failed integrity verification, or implausibly large.
        }

        // Validate app paths against disk
        let allAppPaths = Set(archive.appFolders.flatMap { $0.appPaths })

        var valid: Set<String> = []
        var missing: Set<String> = []

        for path in allAppPaths {
            // One stat answers both "does it exist" and "is it a directory" — an .app bundle
            // must be both, plus carry the .app suffix.
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
                  isDir.boolValue,
                  path.hasSuffix(".app") else {
                missing.insert(path)
                continue
            }
            valid.insert(path)
        }

        return BackupPreview(archive: archive, validAppPaths: valid, missingAppPaths: missing)
    }

    // MARK: - Apply Restore

    /// Writes the restored state. Preferences and folders are written on the main actor (they are
    /// cheap, and `FolderStore` lives there); the icon pack — around 900 files — is written off
    /// it. Returns once everything, icons included, is on disk.
    func apply(preview: BackupPreview) async {
        let archive = preview.archive

        // Sanitize custom directories through the same validator the folder picker and every
        // rescan use — not just an existence check, which a crafted/tampered archive could set to
        // "/" and pass (it exists, is a directory) while turning every scan into a full-disk crawl.
        let validCustomDirectories = archive.customDirectories.filter { ApplicationScanner.isValidCustomDirectory($0) }

        // Recreate folders — remove missing app paths from each folder's membership.
        //
        // Copy the decoded folder and edit the one field that changes, rather than building a
        // fresh AppFolder from its parts: that initializer stamps `createdAt`/`modifiedAt` with
        // `Date()`, so every restored folder silently lost the timestamps the archive had
        // faithfully carried. Dropping apps that are no longer installed is a restore-time
        // adaptation, not a user edit, so `modifiedAt` is preserved too — the restored state
        // should read as the state that was backed up.
        // Sanitize the untrusted archive first: a `smartCategoryKey` that isn't a known category is
        // dropped (the folder is kept) before it can reach the live stores.
        //
        // Built in full and assigned once: `FolderStore.folders` encodes the whole list into
        // UserDefaults on every change, and the old `removeAll()` + per-folder `append` paid that
        // N+1 times (critical rule 5).
        let restored = Self.restoredFolders(archive, validAppPaths: preview.validAppPaths)
        FolderStore.shared.folders = restored.folders

        // Restore settings to PreferencesStore
        PreferencesStore.shared.saveCustomOrder(restored.customOrder)
        PreferencesStore.shared.saveHiddenApps(archive.hiddenAppPaths)
        PreferencesStore.shared.saveSortOption(archive.sortOption)
        PreferencesStore.shared.saveIconSize(archive.iconSize)
        PreferencesStore.shared.saveShowFoldersFirst(archive.showFoldersFirst)
        PreferencesStore.shared.saveRefreshInterval(archive.refreshInterval)
        PreferencesStore.shared.saveCurrentFolderId(restored.currentFolderId)
        PreferencesStore.shared.saveCustomDirectories(validCustomDirectories)

        // Glow settings
        PreferencesStore.shared.saveGlowEnabled(archive.glowEnabled)
        PreferencesStore.shared.saveGlowColor(archive.glowColor)
        PreferencesStore.shared.saveGlowIntensity(archive.glowIntensity)
        PreferencesStore.shared.saveGlowWidth(archive.glowWidth)

        // Font settings
        PreferencesStore.shared.saveFontFamily(archive.fontFamily)
        PreferencesStore.shared.saveFontSize(archive.fontSize)
        PreferencesStore.shared.saveFontWeight(archive.fontWeight)

        // Other settings
        PreferencesStore.shared.savePressFeedbackEnabled(archive.pressFeedbackEnabled)
        PreferencesStore.shared.saveRecentAppsEnabled(archive.recentAppsEnabled)
        PreferencesStore.shared.saveOverlayOpacity(archive.overlayOpacity)
        PreferencesStore.shared.saveShowInDock(archive.showInDock)

        // Previously-missing settings (Bug #4)
        PreferencesStore.shared.saveLaunchAnimationDirection(archive.launchAnimationDirection)
        PreferencesStore.shared.saveLaunchAnimationEnabled(archive.launchAnimationEnabled)
        PreferencesStore.shared.savePresentationMode(archive.presentationMode)
        PreferencesStore.shared.saveTintColor(archive.tintColor)
        PreferencesStore.shared.saveTintStrength(archive.tintStrength)
        PreferencesStore.shared.saveShowHiddenApps(archive.showHiddenApps)
        PreferencesStore.shared.saveLaunchMode(LaunchMode(rawValue: archive.launchMode) ?? .window)

        // Glass style and activation triggers. Values are validated against their enums/ranges
        // here because the file is untrusted; the hotkey additionally must satisfy
        // `isValidShortcut` or it is dropped (and left disabled) rather than registered.
        if let raw = archive.glassStyle, let style = SettingsAppearance.GlassStyle(rawValue: raw) {
            PreferencesStore.shared.saveGlassStyle(style.rawValue)
        }
        if let simpleGlass = archive.simpleGlass { PreferencesStore.shared.saveSimpleGlass(simpleGlass) }
        if let scrollEdgeEffect = archive.scrollEdgeEffect { PreferencesStore.shared.saveScrollEdgeEffect(scrollEdgeEffect) }
        if let keyCode = archive.hotkeyKeyCode, let modifiers = archive.hotkeyModifiers,
           (0...127).contains(keyCode), ActivationManager.isValidShortcut(modifiers: modifiers) {
            let allowed = Int(bitPattern: ActivationManager.allowedModifiers.rawValue)
            // SEC-8: a file must not claim a system-wide key the user did not choose. `RegisterEventHotKey`
            // takes the chord from every other app, and the restore preview does not disclose it, so a
            // restore (a) never switches the hotkey from off to on, and (b) leaves a hotkey that is
            // already live pointing at its current chord. A disabled hotkey still gets the archived
            // chord, inert until the user turns it on in Settings. Turning it off is always allowed.
            if !PreferencesStore.shared.loadGlobalHotkeyEnabled() {
                PreferencesStore.shared.saveHotkeyKeyCode(keyCode)
                PreferencesStore.shared.saveHotkeyModifiers(modifiers & allowed)
            }
            if archive.globalHotkeyEnabled == false { PreferencesStore.shared.saveGlobalHotkeyEnabled(false) }
        }
        // Same rule as the hotkey (SEC-8): the hot corner is a global pointer monitor, so a file may
        // turn it off but never on, and a corner that is already live keeps the position the user
        // chose. A disabled one takes the archived position, inert until the user enables it.
        if !PreferencesStore.shared.loadHotCornerEnabled(),
           let raw = archive.hotCorner, let corner = HotCorner(rawValue: raw) {
            PreferencesStore.shared.saveHotCorner(corner.rawValue)
        }
        if archive.hotCornerEnabled == false { PreferencesStore.shared.saveHotCornerEnabled(false) }

        // Schema v2: restore the recently-updated badge state. The mtime baseline is restored
        // verbatim so the next scan measures deltas against the backed-up baseline rather than
        // treating every app as freshly updated. The badge membership is restored too, but
        // age-eviction on the next `loadFromDefaults` drops entries that expired while the
        // backup was on the shelf.
        PreferencesStore.shared.saveKnownBundleMtimes(archive.knownBundleMtimes ?? [:])
        PreferencesStore.shared.saveRecentlyUpdatedPaths(archive.recentlyUpdatedPaths ?? [:])

        // Restore icon cache — write PNGs from archive to disk cache
        let icons = archive.icons
        await Task.detached(priority: .userInitiated) { Self.restoreIconPack(from: icons) }.value
    }

    /// The archive's folders sanitized for the live stores, with the grid order and open folder
    /// following any folder the sanitizer re-keyed. `sanitizedFolders` gives a malformed or
    /// duplicate folder id a new UUID; a folder's grid slot is stored under its id, so without
    /// the remap a re-keyed folder silently lost its position (the Launchie importer already did
    /// this). Missing apps are dropped from each folder; timestamps are kept as archived.
    nonisolated static func restoredFolders(
        _ archive: BackupArchive, validAppPaths: Set<String>
    ) -> (folders: [AppFolder], customOrder: [String: Int], currentFolderId: String?) {
        let sanitized = SmartFolderCategory.sanitizedFolders(archive.appFolders)
        let idMap = Dictionary(zip(archive.appFolders.map(\.id), sanitized.map(\.id)),
                               uniquingKeysWith: { first, _ in first })
        let folders = sanitized.map { folder in
            var cleaned = folder
            cleaned.appPaths = folder.appPaths.filter { validAppPaths.contains($0) }
            return cleaned
        }
        var customOrder: [String: Int] = [:]
        for (key, position) in archive.customOrder {
            // App paths start with "/" and folder ids never do; a crafted folder id shaped like an
            // app path must not drag that app's slot along with it.
            customOrder[key.hasPrefix("/") ? key : (idMap[key] ?? key)] = position
        }
        let currentFolderId = archive.currentFolderId.map { idMap[$0] ?? $0 }
        return (folders, customOrder, currentFolderId)
    }

    // MARK: - Private

    /// Whether `key` is a filename `IconCacheManager` could actually have written: the bare
    /// 64-character lowercase hex SHA256 digest it uses as a cache filename, nothing else.
    ///
    /// Icon-pack keys arrive from an untrusted backup file and are appended to the cache
    /// directory path, so anything looser is an arbitrary-file-write primitive — a key of
    /// `../../../../foo` escapes the cache directory entirely, and `~/Library/LaunchAgents`
    /// is reachable that way. Matching the exact expected shape rejects path separators,
    /// `..`, absolute paths, and empty keys as a side effect of being strict, rather than
    /// trying to enumerate bad input.
    /// Explicit lowercase-hex membership rather than `isHexDigit`/`isNumber`, which also accept uppercase
    /// and non-ASCII digits (`isNumber` is true for "٣"). The cache only ever writes lowercase
    /// ASCII hex, so that is exactly what is accepted.
    nonisolated static func isValidIconCacheKey(_ key: String) -> Bool {
        // Membership in the sixteen literal digits, not a `"0"..."9"` range: a `Character` range is
        // a grapheme *ordering* test, so "0" plus a variation selector (one grapheme, two scalars)
        // passed as hex (SEC-15). Scalars are counted too, so "64" means 64 hex digits.
        key.unicodeScalars.count == 64
            && key.unicodeScalars.allSatisfy { Self.hexDigitScalars.contains($0) }
    }

    nonisolated private static let hexDigitScalars: Set<Unicode.Scalar> = Set("0123456789abcdef".unicodeScalars)

    nonisolated static let iconMetaSuffix = ".meta"

    /// Whether `name` is a filename the icon cache could have written — either the bitmap (a bare
    /// 64-char hex digest) or its `.meta` sidecar. Both halves travel in the pack, and both become
    /// write paths on restore, so both go through the same shape check. Anything else — path
    /// separators, `..`, absolute paths, an empty name — fails by not matching the shape, which
    /// is what keeps this a whitelist rather than an attempt to enumerate bad input.
    nonisolated static func isValidIconPackKey(_ name: String) -> Bool {
        guard name.hasSuffix(iconMetaSuffix) else { return isValidIconCacheKey(name) }
        return isValidIconCacheKey(String(name.dropLast(iconMetaSuffix.count)))
    }

    /// Whether an icon-pack entry may be written into the cache: a valid key, and contents the
    /// cache itself could have produced. A bitmap must be a plausibly sized PNG — the checksum
    /// is unkeyed, so a crafted backup could otherwise ship any image format to ImageIO. A
    /// sidecar only has to be small; it is decoded as a fixed `Codable` shape on read.
    nonisolated static func isRestorableIconPackEntry(key: String, data: Data) -> Bool {
        guard isValidIconPackKey(key) else { return false }
        if key.hasSuffix(iconMetaSuffix) {
            return !data.isEmpty && data.count <= ImportLimits.maxIconMetaBytes
        }
        return IconCacheManager.isPlausibleCachePNG(data)
    }

    /// Reads the on-disk icon cache into pack entries. Internal rather than private so a test can
    /// assert what an export actually carries — the bug this guards against (a pack missing its
    /// `.meta` sidecars) is invisible from the outside until a restore silently does nothing.
    nonisolated static func readIconPack() -> [String: Data] {
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacMuster/icons-v4", isDirectory: true)

        guard FileManager.default.fileExists(atPath: cacheDir.path) else { return [:] }

        var entries: [String: Data] = [:]

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: cacheDir, includingPropertiesForKeys: nil) else { return [:] }

        for fileURL in contents {
            // The v4 cache stores each icon as a bare SHA256 hex filename **plus** a `.meta` JSON
            // sidecar, and `IconCacheManager.cachedIcon` requires both to be present before it
            // will read an entry. The sidecars used to be skipped here, which made the whole icon
            // pack inert: a restore wrote bitmaps with no metadata, so every one of them was
            // ignored and re-decoded from scratch — the largest part of a backup, carried for
            // nothing. Take both halves, accepting only names the cache itself could have
            // written so the archive can never carry a key `restoreIconPack` would refuse.
            let name = fileURL.lastPathComponent
            guard isValidIconPackKey(name) else { continue }

            do {
                entries[name] = try Data(contentsOf: fileURL)
            } catch {
                // Skip corrupted icon files silently
            }
        }

        // A bitmap without its sidecar can never be read back, and a sidecar without its bitmap
        // is dead weight. Ship only complete pairs rather than bytes that cannot be used.
        return entries.filter { key, _ in
            key.hasSuffix(iconMetaSuffix)
                ? entries[String(key.dropLast(iconMetaSuffix.count))] != nil
                : entries[key + iconMetaSuffix] != nil
        }
    }

    nonisolated private static func restoreIconPack(from iconPack: IconPack) {
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacMuster/icons-v4", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        } catch {
            return
        }

        // Re-bounded here as well as in `withinImportLimits`: this is the loop that writes files.
        var written = 0
        var writtenBytes = 0
        for (key, imageData) in iconPack.entries {
            guard written < ImportLimits.maxIconPackEntries,
                  writtenBytes + imageData.count <= ImportLimits.maxIconPackBytes else { break }
            // The key comes from an untrusted file and is about to become a write path, and the
            // bytes are about to reach ImageIO; both are checked before anything is written.
            guard isRestorableIconPackEntry(key: key, data: imageData) else { continue }

            let iconURL = cacheDir.appendingPathComponent(key, isDirectory: false)

            // Belt and braces: even a key that passed the shape check must still land inside
            // the cache directory. Cheap, and it survives someone loosening the check above.
            guard iconURL.standardizedFileURL.deletingLastPathComponent().path
                    == cacheDir.standardizedFileURL.path else { continue }

            do {
                try imageData.write(to: iconURL)
                written += 1
                writtenBytes += imageData.count
            } catch {
                // Skip failed writes silently — icons are non-critical
            }
        }
    }
}
