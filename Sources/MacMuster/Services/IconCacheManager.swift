import Foundation
import AppKit
import CryptoKit
import UniformTypeIdentifiers

extension Sequence where Element == UInt8 {
    /// Lowercase hex. A digest is hex-encoded on every cache read, write and delete, and
    /// `map { String(format: "%02x", $0) }.joined()` made 32 `String(format:)` calls plus an
    /// intermediate array each time.
    nonisolated var hexString: String {
        let digits = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(underestimatedCount * 2)
        for byte in self {
            bytes.append(digits[Int(byte >> 4)])
            bytes.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Which light/dark variant an icon was rendered under.
///
/// Resolving the appearance is main-actor work (`NSApp.effectiveAppearance`), but icons are
/// decoded and cached on the cooperative pool. So callers resolve this once on the main actor
/// and pass the value down — the cache and the rasterizer never read `NSApp` themselves.
/// Carrying it explicitly also pins one batch to one appearance: if the user toggles the theme
/// mid-decode, every icon in flight still gets stored under the key it was rendered for,
/// instead of writing a dark bitmap into the light slot where nothing would ever correct it.
enum IconAppearance: String, CaseIterable, Codable, Sendable {
    case light
    case dark

    /// The appearance currently in effect.
    ///
    /// `NSApp` is an implicitly-unwrapped optional that is nil until the application object
    /// exists — never the case in the running app, but true in unit tests and headless use.
    /// Falling back to light beats trapping.
    @MainActor
    static var current: IconAppearance {
        guard let app = NSApp else { return .light }
        return app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    var nsAppearance: NSAppearance? {
        NSAppearance(named: self == .dark ? .darkAqua : .aqua)
    }
}

/// Manages persistent on-disk caching of decoded app icons.
/// Caches icons by app bundle path with modification-time tracking for automatic invalidation.
/// Icon variants for light and dark appearances are cached separately with appearance-aware keys.
nonisolated final class IconCacheManager: @unchecked Sendable {
    static let shared = IconCacheManager()
    private init() {}

    /// Guards the per-path load bookkeeping below. Held only for dictionary and set updates and
    /// for the final publication check: PNG encoding and disk writes happen outside it, because
    /// the main actor takes this lock on every icon batch (`isCurrentIconLoad`).
    private let iconLoadLock = NSLock()
    /// The newest load for each path. Only that load may publish, so a superseded decode is dropped.
    private var iconLoadIDs: [String: UUID] = [:]
    /// Paths whose forced refresh has purged the cache but not yet published a replacement. Reads
    /// are refused while a path is in this set, so a purged variant cannot be served back.
    private var forcedRefreshPending = Set<String>()
    /// Apps whose artwork was rewritten in place, with the bundle mtime at which that was seen. The
    /// system's icon cache is keyed on that mtime, so `NSWorkspace` keeps answering with the old
    /// artwork until it moves. Kept outside the icon cache on purpose: "Refresh Now" wipes the cache
    /// and re-decodes, and would otherwise draw the old artwork and file it as current.
    private var inPlaceEdits: [String: Int] = [:]

    /// Starts a load for `appPath` and returns its identity. A forced load purges every appearance
    /// variant *before* it becomes current. Nothing else can then publish or read a stale variant
    /// in between, and a later ordinary load that supersedes this one cannot skip the purge.
    func beginIconLoad(for appPath: String, force: Bool) -> UUID {
        if force {
            // Before the purge: the recorded fingerprint is the only evidence of an in-place edit.
            noteInPlaceEdit(for: appPath)
            deleteCacheAllAppearances(for: appPath)
        }
        iconLoadLock.lock()
        defer { iconLoadLock.unlock() }
        let id = UUID()
        iconLoadIDs[appPath] = id
        if force { forcedRefreshPending.insert(appPath) }
        return id
    }

    func isCurrentIconLoad(_ id: UUID, for appPath: String) -> Bool {
        iconLoadLock.lock()
        defer { iconLoadLock.unlock() }
        return iconLoadIDs[appPath] == id
    }

    /// Ends a load. Only the current load clears the forced-refresh marker: a superseded load must
    /// not lift it while the load that replaced it is still decoding.
    func finishIconLoad(_ id: UUID, for appPath: String) {
        iconLoadLock.lock()
        defer { iconLoadLock.unlock() }
        if iconLoadIDs[appPath] == id {
            forcedRefreshPending.remove(appPath)
        }
    }

    /// Where a decode has to read an app's artwork from.
    enum ArtworkSource: Equatable {
        /// `NSWorkspace`, which renders the icon exactly as Finder and the Dock do.
        case workspace
        /// The bundle's own `.icns`, rewritten in place, so `NSWorkspace` still has the old one.
        case iconFile(URL)
        /// `NSWorkspace`, but the asset catalog was rewritten in place and nothing public can render
        /// it afresh. The result may be the old artwork, so it must not be recorded as current.
        case unverifiedWorkspace
    }

    /// The source for a decode of the bundle described by `fingerprint`. An app with an asset-catalog
    /// icon never falls back to its `.icns`: the two differ visibly in most apps that ship both, and
    /// Finder shows the catalog one.
    func artworkSource(for appPath: String, fingerprint: IconFingerprint?) -> ArtworkSource {
        guard let fingerprint else { return .workspace }
        iconLoadLock.lock()
        defer { iconLoadLock.unlock() }
        guard let editedAt = inPlaceEdits[appPath] else { return .workspace }
        guard editedAt == fingerprint.bundle else {
            // The bundle mtime moved since, which makes the system re-read the icon by itself.
            inPlaceEdits[appPath] = nil
            return .workspace
        }
        if fingerprint.usesAssetCatalog { return .unverifiedWorkspace }
        return Self.iconArtwork(for: appPath).map { .iconFile($0.url) } ?? .workspace
    }

    /// True while the system's own copy of the app's icon is known to predate the artwork on disk.
    func hasInPlaceEdit(for appPath: String) -> Bool {
        iconLoadLock.withLock { inPlaceEdits[appPath] != nil }
    }

    /// Records an in-place edit when any cached variant was drawn from different artwork although the
    /// bundle's own mtime has not moved.
    private func noteInPlaceEdit(for appPath: String) {
        guard let current = currentIconFingerprint(for: appPath) else { return }
        let edited = IconAppearance.allCases.contains { appearance in
            guard let recorded = cachedEntry(for: appPath, appearance: appearance)?.iconFingerprint else { return false }
            return recorded.bundle == current.bundle && recorded.artwork != current.artwork
        }
        guard edited else { return }
        iconLoadLock.lock()
        inPlaceEdits[appPath] = current.bundle
        iconLoadLock.unlock()
    }

    /// In-memory layer in front of the disk cache. A cache hit here skips the SHA256 key
    /// derivation, 5 file-existence/stat syscalls, two disk reads (meta + icon), the JSON decode,
    /// and the `CGImageSource` PNG deserialization that the disk path would otherwise do every
    /// time — which matters for icons that scroll back into view and re-hit the cache.
    ///
    /// Cost-limited in *pixels* (width × height per stored image), not entries: the cache holds
    /// two variants per app after a theme toggle, and an unbounded cache is what let the old
    /// variant's bitmaps stay resident indefinitely. The limit is generous enough to hold every
    /// decoded icon at once for large libraries at the fixed raster size (200×200 = 40k per
    /// image; a 400-app library is 16M), while still capping pathological growth. Eviction under
    /// pressure is safe: a miss simply falls through to the on-disk cache, and staleness is
    /// validated by `memoryEntryMtime` + one `stat` on the way back out either way.
    private let memoryCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = IconMetrics.memoryCachePixelLimit
        return cache
    }()

    /// The bundle mtime each in-memory image was rendered for, keyed identically to `memoryCache`.
    ///
    /// Without it a memory hit cannot be validated, and validating only the disk layer fixes
    /// nothing: `cachedIcon` returns memory hits before it looks at anything else, and
    /// `loadMissingIcons(force:)` re-loads through `cachedIcon`. So the six-hourly refresh would
    /// correctly identify a stale icon and then be handed the same stale image straight back out
    /// of memory. Recording the mtime here is what lets a memory hit be checked for one `stat`,
    /// with none of the disk reads the memory layer exists to skip.
    private let memoryEntryMtime = NSCache<NSString, NSDate>()

    /// Record of the last mtime actually read from disk for each app, written through by
    /// `currentBundleModificationTime`.
    ///
    /// This is a *record*, not a shortcut: nothing reads it in place of a fresh `stat`. Treating
    /// it as a shortcut is precisely what broke icon invalidation — see
    /// `currentBundleModificationTime`.
    private let mtimeCache = NSCache<NSString, NSDate>()

    /// The last mtime observed for `appPath`, or nil if none has been observed yet. A pure cache
    /// read — it never touches the disk, so callers deciding staleness want
    /// `currentBundleModificationTime` instead.
    func cachedMtime(for appPath: String) -> Date? {
        return mtimeCache.object(forKey: appPath as NSString) as? Date
    }

    // "v2": the original cache key scheme truncated the path hash to its first 8 bytes, so any
    // two apps sharing an 8-character path prefix (e.g. everything under /System/Applications/
    // or /Applications/) collided on the same cache file. Using a new directory name abandons
    // those corrupted entries rather than risk ever reading one back.
    //
    // "v4": icons are now cached per appearance, so each app has up to two entries (light and
    // dark). v3 entries recorded only `appPath`, which made the two variants indistinguishable
    // once read back off disk — every app appeared twice in `cachedAppPaths()` with no way to
    // tell which was which. A new directory abandons those ambiguous entries; `CacheEntry` now
    // records the appearance it was rendered under.
    private let cacheDir: URL = IconCacheManager.calculateCacheDirectory()

    private static func calculateCacheDirectory() -> URL {
        guard let first = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/MacMuster/icons-v4", isDirectory: true)
        }
        return first.appendingPathComponent("MacMuster/icons-v4", isDirectory: true)
    }

    /// Cache directories abandoned by earlier key schemes. Each bump orphaned its predecessor
    /// (v3 alone runs to ~12 MB for a typical library), and nothing ever reclaimed them.
    private static let supersededCacheDirNames = ["icons", "icons-v2", "icons-v3"]

    /// Removes cache directories left behind by previous key schemes. Safe to call repeatedly;
    /// each name is a directory this class itself created, so there is nothing else to hit.
    func removeSupersededCaches() {
        let parent = cacheDir.deletingLastPathComponent()
        for name in Self.supersededCacheDirNames {
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name, isDirectory: true))
        }
        removeDiscardedCaches()
    }

    /// Name prefix for a cache directory `clearAll` has moved aside for background deletion.
    private var discardedCacheDirPrefix: String { cacheDir.lastPathComponent + "-discarded-" }

    /// Deletes directories `clearAll` moved aside — including any a quit interrupted mid-delete.
    private func removeDiscardedCaches() {
        let parent = cacheDir.deletingLastPathComponent()
        guard let siblings = try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: nil) else { return }
        for url in siblings where url.lastPathComponent.hasPrefix(discardedCacheDirPrefix) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private struct CacheEntry: Codable {
        let appPath: String
        let bundleMtime: Date
        /// Appearance this icon was rasterized under. Without it, the two per-appearance
        /// variants of one app are indistinguishable when enumerated off disk.
        let appearance: IconAppearance
        /// What the icon was drawn from. Optional so entries written before it existed still decode.
        let iconFingerprint: IconFingerprint?
    }

    /// Tries to load a cached icon for the given app path. Returns nil if cache miss or stale.
    ///
    /// Reads the bundle's mtime once, then checks the in-memory cache (no disk I/O on a valid
    /// hit). Only on a miss — or a hit whose bundle has since changed — does it fall through to
    /// the on-disk cache (two disk reads + decode). A disk hit is then promoted into the memory
    /// cache so subsequent reads for the same path cost just the one `stat`.
    func cachedIcon(for appPath: String, appearance: IconAppearance, loadID: UUID? = nil) -> NSImage? {
        iconLoadLock.lock()
        let isPendingForcedRefresh = forcedRefreshPending.contains(appPath)
        let isCurrentLoad = loadID.map { iconLoadIDs[appPath] == $0 } ?? true
        iconLoadLock.unlock()
        guard !isPendingForcedRefresh, isCurrentLoad else { return nil }

        let memKey = memoryCacheKey(appPath, appearance: appearance)
        // One stat up front, shared by the memory and disk checks below. Both layers are caching
        // "the icon as of some mtime", so neither can be trusted without knowing the current one.
        let currentMtime = currentBundleModificationTime(for: appPath)

        if let memory = memoryCache.object(forKey: memKey) {
            if let currentMtime,
               let renderedFor = memoryEntryMtime.object(forKey: memKey) as? Date,
               datesEqualIgnoringSubsecond(currentMtime, renderedFor) {
                return memory
            }
            // The bundle moved on (or we cannot tell). Drop the entry rather than serve an icon
            // for a version of the app that no longer exists.
            memoryCache.removeObject(forKey: memKey)
            memoryEntryMtime.removeObject(forKey: memKey)
        }

        let cacheKey = cacheKey(for: appPath, appearance: appearance)
        let iconURL = cacheDir.appendingPathComponent(cacheKey, isDirectory: false)
        let metaURL = cacheDir.appendingPathComponent(cacheKey + ".meta", isDirectory: false)

        guard FileManager.default.fileExists(atPath: iconURL.path),
              FileManager.default.fileExists(atPath: metaURL.path) else {
            return nil
        }

        // Check if cache is fresh (bundle hasn't been modified since cache was written)
        guard let bundleMtime = currentMtime else {
            return nil
        }

        do {
            let metaData = try Data(contentsOf: metaURL)
            let entry = try JSONDecoder().decode(CacheEntry.self, from: metaData)
            // If bundle's mtime differs from cached mtime, cache is stale
            if !datesEqualIgnoringSubsecond(bundleMtime, entry.bundleMtime) {
                deleteCache(for: appPath, appearance: appearance)
                return nil
            }
        } catch {
            deleteCache(for: appPath, appearance: appearance)
            return nil
        }

        // Load the cached icon image from PNG
        do {
            let imageData = try Data(contentsOf: iconURL)
            // The cache only ever writes PNG, but a restored backup can put any bytes here. Without
            // the shape check and the type pin, ImageIO would sniff and parse whatever format the
            // bytes claim to be, in an unsandboxed process.
            guard Self.isPlausibleCachePNG(imageData),
                  let source = CGImageSourceCreateWithData(imageData as CFData, Self.pngSourceOptions),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                // Corrupt PNG: drop it, or every session re-reads and fails to decode it.
                deleteCache(for: appPath, appearance: appearance)
                return nil
            }
            let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            if let loadID {
                iconLoadLock.lock()
                guard iconLoadIDs[appPath] == loadID, !forcedRefreshPending.contains(appPath) else {
                    iconLoadLock.unlock()
                    return nil
                }
                storeInMemory(nsImage, key: memKey, renderedFor: bundleMtime)
                iconLoadLock.unlock()
            } else {
                storeInMemory(nsImage, key: memKey, renderedFor: bundleMtime)
            }
            return nsImage
        } catch {
            // If PNG decode fails, delete corrupted cache entry
        }

        deleteCache(for: appPath, appearance: appearance)
        return nil
    }

    /// True when a cached icon for this appearance was drawn from the artwork now in the bundle.
    /// Costs one small `.meta` read, one `Info.plist` read and two `stat`s, against a decode of
    /// several ms, so launches and bundle events can both afford it. Call off the main actor.
    func isCachedIconFresh(for appPath: String, appearance: IconAppearance) -> Bool {
        cachedIconStatus(for: appPath, appearance: appearance) == .current
            && cachedIcon(for: appPath, appearance: appearance) != nil
    }

    enum CachedIconStatus: Equatable {
        case current
        /// The bundle or its icon artwork changed since the icon was drawn.
        case stale
        case uncached
        /// The bundle cannot be read, so there is nothing to draw a replacement from.
        case bundleMissing
    }

    /// Compares what the cached icon was drawn from with what is on disk now. Never drops the entry:
    /// `beginIconLoad` still needs it to tell an in-place edit from a replaced bundle.
    func cachedIconStatus(for appPath: String, appearance: IconAppearance) -> CachedIconStatus {
        guard let current = currentIconFingerprint(for: appPath) else { return .bundleMissing }
        guard let entry = cachedEntry(for: appPath, appearance: appearance) else { return .uncached }
        guard Int(entry.bundleMtime.timeIntervalSince1970) == current.bundle else { return .stale }
        guard let recorded = entry.iconFingerprint else {
            // Written before fingerprints existed. Adopt the artwork on disk as its baseline, or an
            // upgraded library would stay blind to in-place edits until each bundle is replaced.
            writeMeta(CacheEntry(appPath: appPath, bundleMtime: entry.bundleMtime,
                                 appearance: appearance, iconFingerprint: current))
            return .current
        }
        return recorded == current ? .current : .stale
    }

    private func cachedEntry(for appPath: String, appearance: IconAppearance) -> CacheEntry? {
        guard let data = try? Data(contentsOf: metaURL(for: appPath, appearance: appearance)) else { return nil }
        return try? JSONDecoder().decode(CacheEntry.self, from: data)
    }

    private func metaURL(for appPath: String, appearance: IconAppearance) -> URL {
        cacheDir.appendingPathComponent(cacheKey(for: appPath, appearance: appearance) + ".meta", isDirectory: false)
    }

    private func writeMeta(_ entry: CacheEntry) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: metaURL(for: entry.appPath, appearance: entry.appearance), options: .atomic)
    }

    // MARK: - Icon Fingerprint

    /// What decides the bitmap an app renders. The `.app` folder's mtime alone is not enough: a
    /// directory's mtime moves only when its own entries change, so an icon rewritten *inside* the
    /// bundle left the old one looking current.
    struct IconFingerprint: Codable, Equatable, Sendable {
        /// The bundle folder's mtime, in whole seconds.
        let bundle: Int
        /// Name, mtime and size of the one file the icon comes from. Not the whole `Info.plist`: an
        /// app rewriting its plist without changing the icon must not cost a decode.
        let artwork: String
        let usesAssetCatalog: Bool
    }

    /// Reads the disk, so call it off the main actor. Nil when the bundle cannot be read.
    func currentIconFingerprint(for appPath: String) -> IconFingerprint? {
        guard let mtime = currentBundleModificationTime(for: appPath) else { return nil }
        let artwork = Self.iconArtwork(for: appPath)
        return IconFingerprint(bundle: Int(mtime.timeIntervalSince1970),
                               artwork: artwork?.stamp ?? "",
                               usesAssetCatalog: artwork?.isCatalog ?? false)
    }

    /// The file an app's icon comes from: `Assets.car` when the plist names a catalog icon, else the
    /// `.icns` it names. Reads the plist directly because `Bundle` caches it for the life of the
    /// process. The names come from an app bundle, so one that could point outside
    /// `Contents/Resources` is refused.
    private static func iconArtwork(for appPath: String) -> (url: URL, stamp: String, isCatalog: Bool)? {
        let contents = URL(fileURLWithPath: appPath, isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        let plistData = try? Data(contentsOf: contents.appendingPathComponent("Info.plist", isDirectory: false))
        let plist = plistData.flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        } ?? [:]
        func name(_ key: String) -> String? {
            guard let value = plist[key] as? String, !value.isEmpty, value.utf8.count <= 255,
                  !value.contains("/"), value != "..", value != "." else { return nil }
            return value
        }

        if let iconName = name("CFBundleIconName") {
            let catalog = resources.appendingPathComponent("Assets.car", isDirectory: false)
            if let stamp = fileStamp(catalog) { return (catalog, "\(iconName)@\(stamp)", true) }
        }
        var fileName = name("CFBundleIconFile") ?? "AppIcon"
        if !fileName.lowercased().hasSuffix(".icns") { fileName += ".icns" }
        let iconFile = resources.appendingPathComponent(fileName, isDirectory: false)
        return fileStamp(iconFile).map { (iconFile, $0, false) }
    }

    /// `name:mtime:size`, or nil when the file is not there.
    private static func fileStamp(_ url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attributes[.modificationDate] as? Date else { return nil }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        return "\(url.lastPathComponent):\(mtime.timeIntervalSince1970):\(size)"
    }

    /// Saves an icon to cache along with bundle modification time, and returns the image the caller
    /// should keep.
    ///
    /// Writes to both the in-memory cache (for instant subsequent reads) and the on-disk cache
    /// (so the icon survives relaunch).
    ///
    /// The returned (and memory-cached) image is backed by the PNG just encoded, **not** by the
    /// freshly rasterized bitmap passed in. That is the same compressed, lazily decoded form
    /// `cachedIcon` returns on a disk hit, and it is what keeps a cold load cheap: holding the
    /// rasterized bitmaps instead costs 160 KB per icon (200×200×4) for every app in the library —
    /// measured 89 MB steady against 52 MB for a warm start of the same 228 apps — because nothing
    /// is lazy about a bitmap. Only the icons actually drawn get decoded. If the PNG cannot be
    /// produced, the original bitmap is kept: a larger icon beats a missing one.
    @discardableResult
    ///
    /// `bundleMtime` is the mtime read **before** the icon was rasterized. Stat-ing again here would
    /// file an icon drawn from the old bundle under a newer mtime when an update lands in between,
    /// and every later freshness check would then call the stale icon current. Callers that did
    /// not read one first can omit it.
    func cacheIcon(_ icon: NSImage, for appPath: String, appearance: IconAppearance, bundleMtime preRasterMtime: Date? = nil) -> NSImage {
        // Read the mtime before storing, not after: a memory entry with no recorded mtime cannot
        // be validated on the way back out, so it would be discarded on the next read.
        guard let bundleMtime = preRasterMtime ?? currentBundleModificationTime(for: appPath) else {
            return icon
        }
        let fingerprint = currentIconFingerprint(for: appPath)
        let encoded = Self.encodeForCache(icon)
        storeInMemory(encoded.resident, key: memoryCacheKey(appPath, appearance: appearance), renderedFor: bundleMtime)
        if let png = encoded.png {
            writeCacheFiles(png, for: appPath, appearance: appearance, bundleMtime: bundleMtime, iconFingerprint: fingerprint)
        }
        return encoded.resident
    }

    /// Publishes a decoded icon for a load, and returns the image the caller should keep. Returns nil
    /// when the load is no longer current or was cancelled before publication.
    ///
    /// Encoding and the disk write run without the lock. The memory entry and the forced-refresh
    /// marker are updated in one locked step, after a final check that the load is still current
    /// and not cancelled. A file written by a load that is superseded during the write stays valid:
    /// it carries the mtime read before rasterizing, so a changed bundle invalidates it on read.
    ///
    /// `iconFingerprint` is likewise the one read *before* rasterizing. `isVerified: false` hands the
    /// icon back without recording it anywhere, for artwork that may be out of date: the app then
    /// counts as uncached, so the next launch or sweep tries again instead of trusting it.
    @discardableResult
    func cacheIcon(_ icon: NSImage, for appPath: String, appearance: IconAppearance, bundleMtime: Date?,
                   iconFingerprint: IconFingerprint? = nil, isVerified: Bool = true, loadID: UUID) -> NSImage? {
        guard isCurrentIconLoad(loadID, for: appPath) else { return nil }
        let stamp = isVerified ? bundleMtime ?? currentBundleModificationTime(for: appPath) : nil
        let encoded = Self.encodeForCache(icon)
        if let stamp, let png = encoded.png {
            writeCacheFiles(png, for: appPath, appearance: appearance, bundleMtime: stamp, iconFingerprint: iconFingerprint)
        }

        iconLoadLock.lock()
        defer { iconLoadLock.unlock() }
        guard iconLoadIDs[appPath] == loadID, !Task.isCancelled else { return nil }
        if let stamp {
            storeInMemory(encoded.resident, key: memoryCacheKey(appPath, appearance: appearance), renderedFor: stamp)
        }
        forcedRefreshPending.remove(appPath)
        return encoded.resident
    }

    /// PNG-encodes an icon and returns the image to keep: the lazily decoded PNG when encoding
    /// succeeded, else the caller's bitmap. Keeping the PNG-backed form is what keeps a cold load
    /// cheap, since a rasterized bitmap is 160 KB per icon and nothing is lazy about it.
    nonisolated private static func encodeForCache(_ icon: NSImage) -> (resident: NSImage, png: Data?) {
        guard let cgImage = icon.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = pngData(for: cgImage) else {
            return (icon, nil)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let lazy = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return (icon, data)
        }
        // Keep the caller's point size so an in-memory hit reads exactly as it did before.
        return (NSImage(cgImage: lazy, size: icon.size), data)
    }

    /// Writes the icon file and its metadata sidecar. Failure is silent: the cache is not critical.
    private func writeCacheFiles(_ png: Data, for appPath: String, appearance: IconAppearance, bundleMtime: Date,
                                 iconFingerprint: IconFingerprint?) {
        do {
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            let cacheKey = cacheKey(for: appPath, appearance: appearance)
            let iconURL = cacheDir.appendingPathComponent(cacheKey, isDirectory: false)
            let metaURL = cacheDir.appendingPathComponent(cacheKey + ".meta", isDirectory: false)
            try png.write(to: iconURL)

            let entry = CacheEntry(appPath: appPath, bundleMtime: bundleMtime, appearance: appearance,
                                   iconFingerprint: iconFingerprint)
            let metaData = try JSONEncoder().encode(entry)
            try metaData.write(to: metaURL)
        } catch {
            // Silent failure — cache write is not critical
        }
    }

    nonisolated private static var pngSourceOptions: CFDictionary {
        [kCGImageSourceTypeIdentifierHint: UTType.png.identifier] as CFDictionary
    }

    nonisolated private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    /// Whether `data` starts like a PNG the cache could have written: the PNG signature, an IHDR
    /// chunk first, and a width and height in `1...maxPixelSize`.
    ///
    /// Read by hand from the first 24 bytes rather than through ImageIO: the point is to refuse
    /// untrusted bytes (a restored icon pack) before any image parser sees them, and to bound the
    /// size a header can make the decoder allocate.
    nonisolated static func isPlausibleCachePNG(_ data: Data, maxPixelSize: Int = ImportLimits.maxIconPixelSize) -> Bool {
        let header = [UInt8](data.prefix(24))
        guard header.count == 24,
              Array(header[0..<8]) == pngSignature,
              Array(header[12..<16]) == Array("IHDR".utf8) else { return false }
        func bigEndian(_ range: Range<Int>) -> Int {
            header[range].reduce(0) { ($0 << 8) | Int($1) }
        }
        let width = bigEndian(16..<20)
        let height = bigEndian(20..<24)
        return (1...maxPixelSize).contains(width) && (1...maxPixelSize).contains(height)
    }

    nonisolated private static func pngData(for image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Returns cached app paths along with their cached mtimes, for the appearance currently
    /// in effect. Used by the background refresh to detect stale entries.
    ///
    /// Filtering by appearance is what keeps each app path appearing **at most once**: an app
    /// that has been rendered under both light and dark has two cache entries, and returning
    /// both would hand callers a list with duplicate keys.
    func cachedAppPaths(appearance: IconAppearance) -> [(appPath: String, cachedMtime: Date)] {
        allCacheEntries()
            .filter { $0.appearance == appearance }
            .map { ($0.appPath, $0.bundleMtime) }
    }

    /// Every distinct app path in the cache, across all appearances. Used for pruning, which
    /// must see an app even if its only cached variant belongs to the other appearance.
    func allCachedAppPaths() -> Set<String> {
        Set(allCacheEntries().map(\.appPath))
    }

    private func allCacheEntries() -> [CacheEntry] {
        guard FileManager.default.fileExists(atPath: cacheDir.path) else {
            return []
        }

        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: cacheDir, includingPropertiesForKeys: nil) else {
            return []
        }

        var results: [CacheEntry] = []
        let decoder = JSONDecoder()
        for fileURL in contents {
            guard fileURL.pathExtension == "meta" else { continue }
            guard let metaData = try? Data(contentsOf: fileURL),
                  let entry = try? decoder.decode(CacheEntry.self, from: metaData) else {
                continue
            }

            results.append(entry)
        }

        return results
    }

    /// Wipes every cached icon — in-memory and on-disk — regardless of bundle mtime.
    /// Unlike the mtime-based invalidation everywhere else, this is for the case where the
    /// decoded icon itself is wrong or corrupted rather than stale: a manual "force refresh"
    /// escape hatch since mtime never changes for a bundle that hasn't been reinstalled.
    func clearAll() {
        memoryCache.removeAllObjects()
        memoryEntryMtime.removeAllObjects()
        mtimeCache.removeAllObjects()
        // A recursive delete of the whole cache (~900 files for a typical library) took ~80 ms,
        // and this runs on the main actor from "Refresh Now". Renaming the directory aside is
        // one syscall and empties the live cache just as completely; the files are then
        // deleted in the background. If the rename fails, fall back to deleting in place.
        let discarded = cacheDir.deletingLastPathComponent()
            .appendingPathComponent(discardedCacheDirPrefix + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.moveItem(at: cacheDir, to: discarded)
        } catch {
            try? FileManager.default.removeItem(at: cacheDir)
            return
        }
        DispatchQueue.global(qos: .utility).async { self.removeDiscardedCaches() }
    }

    /// Drops the in-memory icons rendered under `appearance` for the given app paths.
    ///
    /// When the system theme toggles, every model icon is re-decoded under the new appearance,
    /// so the old variant's bitmaps serve nothing and would otherwise stay resident until
    /// memory pressure evicts them — roughly doubling in-memory icon memory across a toggle.
    /// Only the memory layer is touched: the on-disk entries stay (they are keyed per
    /// appearance), so toggling back re-reads the old variant from disk instead of rasterizing
    /// it again.
    ///
    /// NSCache offers no key enumeration, so the caller supplies the app paths — the full
    /// scanned catalog — rather than the cache discovering its own keys. A decode for the old
    /// appearance that was already in flight when the toggle landed can still re-populate a
    /// memory entry after this runs; that race is bounded to one decode batch, and the entry
    /// is still mtime-validated on its way back out.
    func evictMemoryVariants(for appPaths: [String], appearance: IconAppearance) {
        for appPath in appPaths {
            let memKey = variantKey(appPath, appearance: appearance) as NSString
            memoryCache.removeObject(forKey: memKey)
            memoryEntryMtime.removeObject(forKey: memKey)
        }
    }

    /// Deletes cache entries for apps that no longer exist on disk.
    func pruneDeletedApps(currentAppPaths: Set<String>) {
        pruneDeleted(entries: allCacheEntries(), currentAppPaths: currentAppPaths)
    }

    /// Prunes uninstalled apps and returns `appearance`'s surviving entries from one enumeration.
    /// The 6-hourly refresh needs both, and each `allCacheEntries()` call reads and decodes every
    /// `.meta` file (~900; 32 ms warm / 194 ms cold) — it used to pay that twice, the first time
    /// on the main actor. Call from a background task.
    func pruneDeletedApps(currentAppPaths: Set<String>, keepingEntriesFor appearance: IconAppearance)
        -> [(appPath: String, cachedMtime: Date)] {
        let entries = allCacheEntries()
        pruneDeleted(entries: entries, currentAppPaths: currentAppPaths)
        return entries.filter { $0.appearance == appearance && currentAppPaths.contains($0.appPath) }
            .map { ($0.appPath, $0.bundleMtime) }
    }

    private func pruneDeleted(entries: [CacheEntry], currentAppPaths: Set<String>) {
        // Enumerate across *all* appearances, not just the current one — otherwise a deleted
        // app whose only cached variant belongs to the other appearance is never reclaimed.
        for appPath in Set(entries.map(\.appPath)) {
            guard !currentAppPaths.contains(appPath) else { continue }
            deleteCacheAllAppearances(for: appPath)
            mtimeCache.removeObject(forKey: appPath as NSString)
        }

        // Deliberately no mtime "refresh" pass over the surviving apps. There used to be one, and
        // it did nothing: it called `currentBundleModificationTime`, which at the time returned
        // the cached value, so it wrote each stale entry straight back over itself. Callers now
        // read the disk directly when they need a current mtime, so there is nothing to pre-warm
        // and the syscalls this pass cost bought nothing.
    }

    // MARK: - Private

    /// The one place an in-memory entry is written, so the image and the mtime it was rendered
    /// for can never fall out of step.
    private func storeInMemory(_ image: NSImage, key: NSString, renderedFor mtime: Date) {
        let cost = Int(image.size.width * image.size.height)
        memoryCache.setObject(image, forKey: key, cost: max(cost, 1))
        memoryEntryMtime.setObject(NSDate(timeIntervalSinceReferenceDate: mtime.timeIntervalSinceReferenceDate), forKey: key)
    }

    /// The single definition of how a path and an appearance combine into a cache identity.
    /// Both the memory key and the on-disk filename derive from this, so a variant written
    /// under one appearance can never be read back under another.
    private func variantKey(_ appPath: String, appearance: IconAppearance) -> String {
        "\(appPath)_\(appearance.rawValue)"
    }

    /// Memory cache key includes appearance so light and dark variants are separate in-memory.
    private func memoryCacheKey(_ appPath: String, appearance: IconAppearance) -> NSString {
        variantKey(appPath, appearance: appearance) as NSString
    }

    /// Full SHA256 digest of the path + appearance, hex-encoded — fixed-length and collision-free.
    /// Light and dark variants are cached separately on disk, so switching appearance will find
    /// the variant that was cached for the current appearance.
    func cacheKey(for appPath: String, appearance: IconAppearance) -> String {
        let digest = SHA256.hash(data: Data(variantKey(appPath, appearance: appearance).utf8))
        return digest.hexString
    }

    /// Deletes every cached appearance variant for an app — used when the app itself is gone.
    private func deleteCacheAllAppearances(for appPath: String) {
        for appearance in IconAppearance.allCases {
            deleteCache(for: appPath, appearance: appearance)
        }
    }

    private func deleteCache(for appPath: String, appearance: IconAppearance) {
        let memKey = variantKey(appPath, appearance: appearance) as NSString
        memoryCache.removeObject(forKey: memKey)
        memoryEntryMtime.removeObject(forKey: memKey)

        let cacheKey = cacheKey(for: appPath, appearance: appearance)
        let iconURL = cacheDir.appendingPathComponent(cacheKey, isDirectory: false)
        let metaURL = cacheDir.appendingPathComponent(cacheKey + ".meta", isDirectory: false)

        try? FileManager.default.removeItem(at: iconURL)
        try? FileManager.default.removeItem(at: metaURL)
    }

    /// Reads the bundle's modification time **from disk**, refreshing `mtimeCache` with what it
    /// finds.
    ///
    /// This deliberately does not short-circuit on the cached value. It used to, and that made
    /// the whole staleness mechanism inert: the cache was only ever written by this method, so
    /// once an entry existed nothing re-read the disk for the rest of the session. Every caller
    /// that asked "has this bundle changed?" was handed back the same value that was recorded
    /// when the icon was cached, so the answer was always "no" — an app updated while MacMuster
    /// was running kept its old icon, and `refreshCachedIcons` could never find anything stale.
    ///
    /// A `stat` is on the order of a microsecond, and the paths that call this are already doing
    /// disk reads or PNG decodes, so there is nothing to buy back by caching the answer.
    func currentBundleModificationTime(for appPath: String) -> Date? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: appPath)
        guard let mtime = attrs?[.modificationDate] as? Date else {
            // Covers both "no such file" and an unreadable bundle; the separate fileExists check
            // this used to do first was a second syscall for information attributesOfItem already
            // reports by failing.
            mtimeCache.removeObject(forKey: appPath as NSString)
            return nil
        }
        mtimeCache.setObject(NSDate(timeIntervalSinceReferenceDate: mtime.timeIntervalSinceReferenceDate), forKey: appPath as NSString)
        return mtime
    }

    private func datesEqualIgnoringSubsecond(_ d1: Date, _ d2: Date) -> Bool {
        // Compare only to the second (ignore subsecond precision)
        return Int(d1.timeIntervalSince1970) == Int(d2.timeIntervalSince1970)
    }
}
