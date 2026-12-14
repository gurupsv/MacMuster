import Foundation

/// Watches directory trees and reports changes that look like an app being installed or removed.
///
/// Uses FSEvents rather than a `DispatchSource` per directory: one kernel subscription covers a
/// whole tree, it survives the watched directory being replaced, and it coalesces bursts — an
/// app install touches hundreds of paths and should produce one callback, not hundreds.
///
/// The callback arrives on a background queue. Callers are expected to hop to whatever isolation
/// they need and to debounce further; this type deliberately does no scheduling of its own.
final class DirectoryWatcher {

    /// How long FSEvents batches events before delivering. Paired with `kFSEventStreamCreateFlagNoDefer`
    /// the first event in a quiet period is delivered immediately and the rest of the burst is
    /// throttled, which is what makes a fresh install register promptly instead of at the end
    /// of a long copy.
    private static let latencySeconds: CFTimeInterval = 0.5

    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.macmuster.directory-watcher", qos: .utility)
    private let onChange: () -> Void
    private let onBundleChange: (String) -> Void
    private let onDirectoryChange: ([String]) -> Void

    init(
        onChange: @escaping () -> Void,
        onBundleChange: @escaping (String) -> Void = { _ in },
        onDirectoryChange: @escaping ([String]) -> Void = { _ in }
    ) {
        self.onChange = onChange
        self.onBundleChange = onBundleChange
        self.onDirectoryChange = onDirectoryChange
    }

    deinit {
        stop()
    }

    /// Starts watching `paths`, replacing any previous subscription. Passing an empty array
    /// just stops watching.
    func start(paths: [String]) {
        stop()

        let existing = paths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .compactMap(Self.canonicalPath)
        guard !existing.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        // `eventPaths` is a CFArray of CFString only because of `kFSEventStreamCreateFlagUseCFTypes`
        // below. Without that flag it arrives as a `char **`, and bridging it as an NSArray
        // silently yields no paths at all rather than failing outright.
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            watcher.handleEvents(paths)
        }

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            existing as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            Self.latencySeconds,
            FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
                    | kFSEventStreamCreateFlagNoDefer
                    | kFSEventStreamCreateFlagIgnoreSelf
            )
        ) else {
            return
        }

        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil

        // `info` in the stream context is an unretained pointer to `self`. Invalidate stops any
        // *new* callback from being scheduled, but one already dispatched to `queue` can still be
        // mid-flight; without this drain, a caller that nils its reference to us right after
        // `stop()` returns (see `LibraryScanState.cleanupTimerAndObservers`) can free `self` while
        // that callback is still dereferencing the pointer. `queue` is serial and the callback
        // itself runs on `queue`, so an empty sync block here only returns once anything already
        // running or queued ahead of it — including that callback — has finished.
        queue.sync {}
    }

    /// Routes one FSEvents batch. Icon-relevant writes inside a bundle request a debounced icon
    /// refresh for that app only; ordinary in-bundle churn is dropped. Changes that land outside
    /// any bundle, and bundle-root events, still request a full rescan.
    func handleEvents(_ paths: [String]) {
        var shouldRescan = false
        var changedBundles = Set<String>()
        var changedDirectories = Set<String>()
        for path in paths where !Self.isDotfileChurn(path) {
            if let bundlePath = Self.appBundlePath(for: path) {
                // Writes such as `MacOS/` or an app's own caches cannot change the icon, and a
                // re-decode per write would cost a decode on every app that writes to itself.
                if Self.affectsAppIcon(path, inBundle: bundlePath) { changedBundles.insert(bundlePath) }
                // A path naming the bundle itself can be either an install/removal or an update.
                if !Self.isInsideAppBundle(path) { shouldRescan = true }
            } else if !Self.isInsideAppBundle(path) {
                shouldRescan = true
                changedDirectories.insert((path as NSString).standardizingPath)
            }
        }

        for bundlePath in changedBundles { onBundleChange(bundlePath) }
        if !changedDirectories.isEmpty { onDirectoryChange(Array(changedDirectories)) }
        if shouldRescan { onChange() }
    }

    /// Returns the innermost app bundle containing `path`, including `path` itself when it names
    /// a bundle. FSEvents reports canonical paths, so callers can reconcile this with scanned app
    /// paths without relying on a bundle root's modification time (nested resources may change
    /// without touching that root).
    static func appBundlePath(for path: String) -> String? {
        let components = (path as NSString).pathComponents.filter { $0 != "/" }
        guard let bundleIndex = components.lastIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return "/" + components.prefix(bundleIndex + 1).joined(separator: "/")
    }

    /// True when a change at `path` inside `bundlePath` could alter the app's icon: the bundle root
    /// (replaced or touched by an updater), `Contents`, `Contents/Info.plist`, `Contents/Resources`,
    /// or an `.icns`/`.car` file directly in `Contents/Resources`. Everything else (`MacOS`,
    /// `Frameworks`, `_CodeSignature`, caches an app writes into itself) is churn.
    static func affectsAppIcon(_ path: String, inBundle bundlePath: String) -> Bool {
        let bundleDepth = (bundlePath as NSString).pathComponents.filter { $0 != "/" }.count
        let relative = Array((path as NSString).pathComponents.filter { $0 != "/" }.dropFirst(bundleDepth))
        switch relative.count {
        case 0:
            return true
        case 1:
            return relative[0] == "Contents"
        case 2:
            return relative[0] == "Contents" && (relative[1] == "Info.plist" || relative[1] == "Resources")
        case 3:
            guard relative[0] == "Contents", relative[1] == "Resources" else { return false }
            let fileExtension = (relative[2] as NSString).pathExtension.lowercased()
            return fileExtension == "icns" || fileExtension == "car"
        default:
            return false
        }
    }

    /// Fully resolves a path, following symlinks in every component.
    ///
    /// FSEvents reports and matches against real paths, so a stream rooted at a symlinked path
    /// silently delivers nothing. `/var` → `/private/var` is the case that bites in practice —
    /// and neither `NSString.resolvingSymlinksInPath` nor `URL.resolvingSymlinksInPath()` will
    /// resolve it, since both deliberately leave `/private` prefixes alone. Only `realpath(3)`
    /// does. Relevant beyond temp directories: a user-added scan directory can sit behind a
    /// symlink to another volume.
    static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// True when the change happened *within* an app bundle rather than alongside one.
    ///
    /// FSEvents watches whole trees, so an app rewriting its own resources reports paths like
    /// `/Applications/Foo.app/Contents/Resources`. Those are ordinary app usage, not installs,
    /// and rescanning on them would mean a rescan every time any installed app touches itself.
    /// A bundle being created or deleted reports the *containing* directory, which has no `.app`
    /// component before its last one, so it still gets through.
    static func isInsideAppBundle(_ path: String) -> Bool {
        // FSEvents reports directories with a trailing slash ("/Applications/Foo.app/"), and
        // `pathComponents` turns that into a final "/" element. Dropping those first keeps
        // `dropLast()` aligned with the real last component — otherwise it shifts by one and a
        // newly created bundle is misjudged as churn *inside* a bundle, filtering out the very
        // install this watcher exists to catch.
        let components = (path as NSString).pathComponents.filter { $0 != "/" }
        return components.dropLast().contains { $0.hasSuffix(".app") }
    }

    /// True when the changed item itself is a dotfile — `.DS_Store`, `.Spotlight-V100`,
    /// `.fseventsd`, `.localized`, and the like.
    ///
    /// Finder and the OS write these constantly from routine, install-unrelated activity — merely
    /// opening `/Applications` in Finder updates `.DS_Store` there — and every one triggers a full
    /// rescan of every scan directory a second later, since a filesystem-triggered refresh
    /// deliberately bypasses the mtime staleness guard (an install into an existing subdirectory
    /// leaves the parent's own mtime untouched, so that guard can't be trusted to skip *those*).
    /// Safe to filter unconditionally: `ApplicationScanner` only ever picks up entries whose name
    /// ends in ".app", so a change confined to a dotfile can never be the install/removal this
    /// watcher exists to catch.
    static func isDotfileChurn(_ path: String) -> Bool {
        (path as NSString).lastPathComponent.hasPrefix(".")
    }
}
