import AppKit
import UniformTypeIdentifiers

/// Handles icon loading, folder icon composition, and caching.
@MainActor
final class IconService {
    static let shared = IconService()

    /// Composited folder icons, regenerated whenever a member app's icon changes. Cost-limited
    /// in pixels like `IconCacheManager`'s cache so an unusual number of folders cannot grow it
    /// without bound; a folder icon is 120×120, so this holds up to ~340 folders.
    private let folderIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = IconMetrics.folderIconCachePixelLimit
        return cache
    }()
    private init() {}

    /// Drawn in a folder composite for a member whose icon has not been decoded yet.
    ///
    /// The composite used to fall back to `NSWorkspace.icon(forFile:)` per unloaded member, and
    /// the drawing handler runs lazily on the main thread at paint time — about 13 ms per folder,
    /// so a screen of folders right after a theme toggle or cache reset hitched for well over
    /// 100 ms. The generic icon is resolved once and shared. The placeholder never sticks: every
    /// member's icon is loaded with the rest of the library, and `refreshFolderIcons` redraws
    /// the folder as those icons land.
    private lazy var pendingMemberIcon: NSImage = NSWorkspace.shared.icon(for: .applicationBundle)
    
    /// Rasterizes an app icon to a fixed-size bitmap on a background thread.
    /// Forces decode + downscale once, so SwiftUI just blits a small bitmap on the main thread.
    ///
    /// `appearance` pins which light/dark variant gets drawn. Without it the icon resolves
    /// against whatever appearance the drawing thread happens to inherit, which is the current
    /// system theme *at draw time* — so a theme toggle mid-batch would bake the new variant
    /// into a bitmap the caller then files under the old one.
    nonisolated static func rasterize(_ path: String, pixelSize: Int, appearance: IconAppearance) -> NSImage {
        rasterize(pixelSize: pixelSize, appearance: appearance) { NSWorkspace.shared.icon(forFile: path) }
    }

    /// `source` runs inside the appearance, since resolving the icon can depend on it too.
    nonisolated private static func rasterize(pixelSize: Int, appearance: IconAppearance, source: () -> NSImage) -> NSImage {
        guard let nsAppearance = appearance.nsAppearance else {
            return rasterizeInCurrentAppearance(source(), pixelSize: pixelSize)
        }
        var result: NSImage!
        nsAppearance.performAsCurrentDrawingAppearance {
            result = rasterizeInCurrentAppearance(source(), pixelSize: pixelSize)
        }
        return result
    }

    nonisolated private static func rasterizeInCurrentAppearance(_ icon: NSImage, pixelSize: Int) -> NSImage {
        // Fallback 1: Try to draw into a CGContext (works for most icons)
        var proposed = NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize)
        if let cg = icon.cgImage(forProposedRect: &proposed, context: nil, hints: nil),
           let ctx = CGContext(data: nil, width: pixelSize, height: pixelSize,
                               bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
            if let scaled = ctx.makeImage() {
                return NSImage(cgImage: scaled, size: NSSize(width: pixelSize, height: pixelSize))
            }
        }

        // Fallback 2: draw the icon through a CGContext of our own rather than NSImage's
        // focus stack.
        //
        // This used to be `lockFocus`/`unlockFocus`, which AppKit documents as main-thread only —
        // and this runs on the cooperative pool, reached from `loadOrDecodeIcon` inside a task
        // group. It is a rarely-taken fallback, so it was a latent corruption/crash rather than a
        // visible one, but there is no reason to keep it: `NSGraphicsContext` over a bitmap
        // context does the same drawing with no shared focus state to race on.
        if let ctx = CGContext(data: nil, width: pixelSize, height: pixelSize,
                               bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            let graphicsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
            let previous = NSGraphicsContext.current
            NSGraphicsContext.current = graphicsContext
            icon.draw(in: NSRect(x: 0, y: 0, width: pixelSize, height: pixelSize),
                      from: .zero, operation: .copy, fraction: 1.0)
            NSGraphicsContext.current = previous
            if let drawn = ctx.makeImage() {
                return NSImage(cgImage: drawn, size: NSSize(width: pixelSize, height: pixelSize))
            }
        }

        // Fallback 3: hand back the undownscaled system icon. Bigger than asked for, but a real
        // icon beats a blank one, and every path above having failed is already exceptional.
        return icon
    }
    
    func generateFolderIcon(_ apps: [Application], for folderId: String? = nil, gridSize: Int = 3) -> NSImage? {
        guard !apps.isEmpty else { return nil }

        // Check cache first
        if let folderId = folderId, let cached = folderIconCache.object(forKey: folderId as NSString) {
            return cached
        }

        let iconSize: CGFloat = 120
        let size = NSSize(width: iconSize, height: iconSize)

        // Adapt the grid to the member count so sparse folders draw fewer, larger cells
        // (2 apps get 2×2 cells, not tiny 3×3 ones), and center the block of rows so the
        // mini-grid fills the tile evenly instead of hugging the top-left. Keeps every
        // folder tile visually the same size regardless of how many apps it contains.
        let drawnCount = min(apps.count, gridSize * gridSize)
        let effectiveGrid = min(gridSize, Int(ceil(Double(drawnCount).squareRoot())))
        let cellSize = iconSize / CGFloat(effectiveGrid)
        let rowCount = Int(ceil(Double(drawnCount) / Double(effectiveGrid)))
        let rowBlockOffsetY = (iconSize - CGFloat(rowCount) * cellSize) / 2

        let placeholder = pendingMemberIcon
        // Use NSImage(size:flipped:drawingHandler:) instead of lockFocus/unlockFocus — safer and more modern.
        let image = NSImage(size: size, flipped: false) { rect -> Bool in
            let clipPath = NSBezierPath(roundedRect: rect, xRadius: 20, yRadius: 20)
            clipPath.addClip()

            for index in 0..<drawnCount {
                let row = index / effectiveGrid
                let col = index % effectiveGrid
                // Center a trailing partial row horizontally; full rows span the width.
                let itemsInRow = row == rowCount - 1 ? drawnCount - row * effectiveGrid : effectiveGrid
                let rowOffsetX = (iconSize - CGFloat(itemsInRow) * cellSize) / 2
                let icon = apps[index].icon ?? placeholder
                let cellRect = NSRect(x: rowOffsetX + CGFloat(col) * cellSize,
                                      y: rowBlockOffsetY + CGFloat(rowCount - 1 - row) * cellSize,
                                      width: cellSize, height: cellSize)
                icon.draw(in: cellRect, from: NSRect.zero, operation: .copy, fraction: 1.0)
            }
            return true
        }

        // Store to cache so subsequent calls hit the fast path
        if let folderId = folderId {
            folderIconCache.setObject(image, forKey: folderId as NSString, cost: Int(iconSize * iconSize))
        }
        return image
    }
    
    func loadMissingIcons(
        for displayOrder: [Application],
        force: Bool = false,
        decodeIcon: @escaping @Sendable (String, Int, IconAppearance) -> NSImage = { path, size, appearance in
            IconService.rasterize(path, pixelSize: size, appearance: appearance)
        }
    ) async -> [(String, NSImage)] {
        let missingPaths = displayOrder.compactMap { app in
            (force || app.icon == nil) ? app.path : nil
        }
        guard !missingPaths.isEmpty else { return [] }

        let appearance = IconAppearance.current
        let cache = IconCacheManager.shared
        let loadIDs = await Task.detached(priority: .utility) {
            Dictionary(
                missingPaths.map { ($0, cache.beginIconLoad(for: $0, force: force)) },
                uniquingKeysWith: { _, newest in newest }
            )
        }.value

        // Each icon loads from cache (instant) or decodes+downscales (background).
        // Fan the batch out across the cooperative thread pool instead of one at a time — but
        // no more than `maxConcurrentIconDecodes` in flight at once. Unbounded fan-out (one
        // task per path) is what spiked memory by hundreds of MB during a full-library
        // re-decode: every icon's 200×200×4-byte raster plus its ImageIO buffers existed
        // simultaneously. A fixed in-flight cap bounds that burst to one small batch's worth
        // while keeping far more parallelism than a serial load, so first-launch icon fill
        // stays fast (see IconServicePerformanceTests).
        let inFlightLimit = min(IconMetrics.maxConcurrentIconDecodes, missingPaths.count)
        return await withTaskGroup(of: (String, NSImage?).self) { group in
            var iterator = missingPaths.makeIterator()
            func enqueue(_ count: Int) {
                for _ in 0..<count {
                    guard let path = iterator.next(), let loadID = loadIDs[path] else { return }
                    group.addTask(priority: .userInitiated) {
                        (path, Self.loadOrDecodeIcon(
                            path,
                            appearance: appearance,
                            force: force,
                            loadID: loadID,
                            decodeIcon: decodeIcon
                        ))
                    }
                }
            }
            enqueue(inFlightLimit)
            var results: [(String, NSImage)] = []
            results.reserveCapacity(missingPaths.count)
            while let (path, icon) = await group.next() {
                if let icon { results.append((path, icon)) }
                enqueue(1)
            }
            // Re-check at the end, not only on arrival: a result validated early can be superseded
            // while the batch waits for slower decodes, and the caller publishes what is returned.
            return results.filter { path, _ in
                guard let loadID = loadIDs[path] else { return false }
                return cache.isCurrentIconLoad(loadID, for: path)
            }
        }
    }

    /// Loads icon from cache if fresh, otherwise decodes fresh and caches.
    ///
    /// Runs on the cooperative pool, so the appearance arrives as a parameter rather than being
    /// read from `NSApp` — and the same value keys the lookup, the draw, and the store.
    nonisolated private static func loadOrDecodeIcon(
        _ path: String,
        appearance: IconAppearance,
        force: Bool,
        loadID: UUID,
        decodeIcon: @Sendable (String, Int, IconAppearance) -> NSImage
    ) -> NSImage? {
        let cache = IconCacheManager.shared
        defer { cache.finishIconLoad(loadID, for: path) }
        guard cache.isCurrentIconLoad(loadID, for: path) else { return nil }
        // A forced load already purged the variants when it began (`beginIconLoad`), so it skips
        // the cache read and decodes.
        if !force,
           let cached = cache.cachedIcon(for: path, appearance: appearance, loadID: loadID) {
            return cache.isCurrentIconLoad(loadID, for: path) ? cached : nil
        }

        // Read before rasterizing so the cache entry is stamped with the version actually drawn.
        let mtimeBeforeRaster = cache.currentBundleModificationTime(for: path)
        let fingerprint = cache.currentIconFingerprint(for: path)
        let pixelSize = IconMetrics.iconRasterPixelSizePx
        let source = cache.artworkSource(for: path, fingerprint: fingerprint)
        var isVerified = source != .unverifiedWorkspace
        let icon: NSImage
        if case .iconFile(let url) = source {
            if let declared = NSImage(contentsOfFile: url.path) {
                icon = rasterize(pixelSize: pixelSize, appearance: appearance) { declared }
            } else {
                // Unreadable (half-written, say): show what the system has, but do not record it.
                icon = decodeIcon(path, pixelSize, appearance)
                isVerified = false
            }
        } else {
            icon = decodeIcon(path, pixelSize, appearance)
        }
        // Publication re-checks currency and cancellation under the cache's lock, so a load
        // cancelled or superseded after this point publishes nothing.
        // Keep what the cache hands back (PNG-backed, decoded lazily), not the rasterized bitmap.
        return cache.cacheIcon(icon, for: path, appearance: appearance, bundleMtime: mtimeBeforeRaster,
                               iconFingerprint: fingerprint, isVerified: isVerified, loadID: loadID)
    }
    
    func updateIconsInPlace(for displayOrder: [Application], with loadedIcons: [(String, NSImage)]) -> [Application] {
        // `loadedIcons` mirrors `displayOrder`, which is not guaranteed to hold distinct paths
        // (the same bundle can be reachable through two scanned directories). Two entries for
        // one path carry the same decoded icon, so either wins — but trapping is not an option.
        let iconsByPath = Dictionary(loadedIcons, uniquingKeysWith: { first, _ in first })
        var order = displayOrder
        for i in order.indices where iconsByPath[order[i].path] != nil {
            order[i].icon = iconsByPath[order[i].path]
        }
        return order
    }
    
    func applicationsPreservingLoadedIcons(from scannedApps: [Application], loadedIconsByPath: [String: NSImage]) -> [Application] {
        scannedApps.map { scannedApp in
            var app = scannedApp
            if app.icon == nil, let loadedIcon = loadedIconsByPath[app.path] {
                app.icon = loadedIcon
            }
            return app
        }
    }

    /// Refreshes folder icons. Only folders whose member app icons are in `changedAppPaths` are
    /// regenerated — the previous behavior evicted and regenerated *every* folder on every icon
    /// batch, which was O(folders × icon-load-passes) even when none of a folder's members changed.
    /// Pass an empty set to regenerate all folders (e.g. on a full reload where icons were reset).
    /// Returns the regenerated composites keyed by folder id, so callers can push them to the
    /// folder tiles on screen.
    @discardableResult
    func refreshFolderIcons(folders: [AppFolder], appPathIndex: [String: Application], changedAppPaths: Set<String>) -> [String: NSImage] {
        var regenerated: [String: NSImage] = [:]
        for folder in folders {
            // Skip folders whose member app icons weren't touched in this batch.
            if !changedAppPaths.isEmpty {
                let folderAffected = folder.appPaths.contains { changedAppPaths.contains($0) }
                guard folderAffected else { continue }
            }

            regenerated[folder.id] = refreshFolderIcon(folder, appPathIndex: appPathIndex)
        }
        return regenerated
    }

    /// Drops and rebuilds one folder's composite regardless of which member icons changed. For a
    /// membership edit: `refreshFolderIcons` selects folders by their *current* members, so it
    /// cannot see the folder an app was just removed from (BUG-10). Nil for an empty folder.
    func refreshFolderIcon(_ folder: AppFolder, appPathIndex: [String: Application]) -> NSImage? {
        folderIconCache.removeObject(forKey: folder.id as NSString)
        let apps = folder.appPaths.compactMap { appPathIndex[$0] }
        return generateFolderIcon(apps, for: folder.id)
    }
}
