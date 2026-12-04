import Foundation

/// Watches directory trees and reports changes that look like an app being installed or removed,
/// plus which existing bundles were rewritten in place (an updated app).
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
    /// Reports which existing `.app` bundles were rewritten in place, and whether anything else in
    /// the watched tree changed (an install, a removal). In-bundle changes are ordinary app usage —
    /// rescanning on them would mean a rescan every time any installed app touches itself — but an
    /// updater rewriting an icon is exactly that case, so callers get the bundle paths to act on.
    let onChange: (_ changedAppPaths: Set<String>, _ directoryChanged: Bool) -> Void

    init(onChange: @escaping (_ changedAppPaths: Set<String>, _ directoryChanged: Bool) -> Void) {
        self.onChange = onChange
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
        var changedAppPaths: Set<String> = []
        var directoryChanged = false
        for path in paths where !Self.isDotfileChurn(path) {
            if let appPath = Self.containingAppBundle(path) {
                // A change *within* an existing bundle — worth reporting, not worth a rescan.
                changedAppPaths.insert(appPath)
            } else {
                directoryChanged = true
            }
        }
        guard !changedAppPaths.isEmpty || directoryChanged else { return }
        onChange(changedAppPaths, directoryChanged)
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

    /// The `.app` bundle `path` refers to, or nil when the change happened alongside bundles.
    ///
    /// A path strictly *inside* a bundle (`.../Foo.app/Contents/Resources`) maps to that bundle:
    /// an updater rewriting files in place. A path that *is* a bundle directory with nothing after
    /// it (`.../NewApp.app/`, the trailing slash FSEvents adds) also maps to itself — that shape is
    /// how FSEvents reports a whole-bundle replacement (the common updater pattern: move Foo.app
    /// aside, copy the new one in), and the bundle deserves its fast icon refresh either way. If it
    /// was instead a fresh install or removal, the parent directory's own event arrives alongside
    /// it and still routes to `directoryChanged` → full rescan; mapping this path to the bundle
    /// costs only an extra staleness check on a path the catalog may not know (a no-op). Note that
    /// for a change inside a *nested* helper bundle (`Xcode.app/Contents/Applications/Simulator.app`)
    /// innermost-wins attributes it to the helper, which is typically not in the catalog — also a
    /// harmless no-op; do not "fix" this towards the outer bundle. `testContainingAppBundlePrefersInnermostBundle` pins it.
    /// Anything else — a plain directory change with no `.app` component — returns nil.
    static func containingAppBundle(_ path: String) -> String? {
        // Same trailing-slash normalization as `isInsideAppBundle`: FSEvents reports directories
        // with a trailing slash, which would otherwise shift every component by one.
        let components = (path as NSString).pathComponents.filter { $0 != "/" && !$0.isEmpty }
        for index in stride(from: components.count - 1, through: 0, by: -1)
        where components[index].hasSuffix(".app") {
            return "/" + components[0...index].joined(separator: "/")
        }
        return nil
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
