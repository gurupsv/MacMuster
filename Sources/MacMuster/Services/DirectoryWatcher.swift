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
    /// Reports the `.app` bundles touched by changes the rescan filter drops — churn inside a
    /// bundle, or a change to a bundle directory itself (created/replaced/removed) — so callers
    /// can do cheap per-app follow-up (e.g. an icon freshness re-check) without triggering a
    /// full directory rescan. Paths are deduplicated across the batch and arrive on the same
    /// background queue as `onChange`. Optional: watchers with no interest in bundle churn pass
    /// nothing and keep the old behavior exactly.
    private let onBundleChange: (([String]) -> Void)?

    init(onChange: @escaping () -> Void, onBundleChange: (([String]) -> Void)? = nil) {
        self.onChange = onChange
        self.onBundleChange = onBundleChange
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

    private func handleEvents(_ paths: [String]) {
        var needsRescan = false
        var affectedBundles: Set<String> = []
        for path in paths where !Self.isDotfileChurn(path) {
            // Churn inside a bundle is not an install or removal, so it stays off the rescan
            // path (a rescan storm on routine app self-touches) — but the bundle's icon may be
            // stale, so report which bundles were touched for cheap per-app follow-up.
            if !Self.isInsideAppBundle(path) { needsRescan = true }
            affectedBundles.formUnion(Self.enclosingAppBundles(path))
        }
        if !affectedBundles.isEmpty { onBundleChange?(Array(affectedBundles)) }
        if needsRescan { onChange() }
    }

    /// Every `.app` bundle that contains `path`, outermost first, plus `path` itself when its own
    /// last component names a bundle (FSEvents reports a created/replaced/removed bundle by the
    /// bundle's path). Empty for paths outside any bundle, e.g. `/Applications`.
    static func enclosingAppBundles(_ path: String) -> [String] {
        // Same trailing-slash handling as `isInsideAppBundle`: FSEvents reports directories with
        // a trailing slash, and the leading "/" component carries no name.
        let components = (path as NSString).pathComponents.filter { $0 != "/" }
        var bundles: [String] = []
        var current = ""
        for component in components.dropLast() {
            current += "/" + component
            if component.hasSuffix(".app") { bundles.append(current) }
        }
        if let last = components.last, last.hasSuffix(".app") {
            current += "/" + last
            bundles.append(current)
        }
        return bundles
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
