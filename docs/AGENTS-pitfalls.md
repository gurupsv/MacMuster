# Pitfalls — past defects, do not reintroduce

Root rules live in [`../AGENTS.md`](../AGENTS.md). Each row below is a defect that shipped or was measured. Read the rows for the area you are touching before you change it. When you fix a new defect of this kind, add a row with the measured cost.

| Wrong | Right | Why |
|-------|-------|-----|
| `for … { observedDict[k] = v }` | `var copy = observedDict; …; observedDict = copy` | Each write fires `didSet` (bump + encode + persist): tens to hundreds of ms per drop on a large grid |
| File I/O / JSON / SHA-256 on the main actor | `await Task.detached { … }.value` | Backup export froze the UI about half a second (~25 MB icon pack) |
| One task per icon in a task group | Bounded in-flight window | Unbounded fan-out spiked memory by hundreds of MB |
| Reading `NSApp` in background code | Resolve on main, pass the value | Data race; wrong appearance baked into cache |
| `NSWorkspace.open(_:)` (sync) | `openApplication(at:configuration:)` async | Blocked main 283–963 ms |
| `openApplication` on a path that may no longer exist | `ApplicationService.launchApplication` checks `fileExists` first and fails fast | LaunchServices shows its own system alert for a missing bundle: users saw it for apps uninstalled since the last scan, and the test run popped several. An *existing but empty* `Foo.app` directory passes the check and still pops \"File Not Found\"; tests must stub `ApplicationService.opener` (see `docs/AGENTS-tests.md`) |
| Cell reading `appPathIndex` | Cell reading its `IconSlot` | Whole-grid redraw per icon batch |
| `NSWorkspace.icon(forFile:)` inside a draw handler | Pre-loaded icon or shared placeholder | 13 ms per folder at paint time |
| Recursive delete of the cache on main | Rename aside, delete in background | ~80 ms for ~900 files |
| `lockFocus` off-main | `NSGraphicsContext` over a `CGContext` | `lockFocus` is main-thread only |
| `Dictionary(uniqueKeysWithValues:)` on disk/scan data | `uniquingKeysWith:` | Duplicate paths trap |
| Layering a decoration over an `NSVisualEffectView` as a hand-added `CALayer` sublayer | Add it as a subview after the material | A bare sublayer was not composited above the material's layer: glass tint drew nothing, even at full strength |
| Per-cell state (hover, press, drop target) as `@State` on the parent, or `set.contains(path)` in a cell | `@State` inside the cell; a per-path flag on `IconSlot` | Every pointer enter/exit re-ran `ContentView.body` (~1.2 evals per hover change); every app launch/quit re-ran ~20 cell bodies. After: 0 and 0 |
| Applying a rescan that matches the live catalog (replace `displayOrder`, bump `dataVersion`, rebuild the index) | `LibraryScanState.catalogsMatch` short-circuit in `refreshDisplayOrder` (not for "Refresh Now") | 5 no-change rescans re-evaluated `ContentView.body` 5 times and re-persisted the update baseline each time; now 0 |
| Rebuilding the blur/material view tree in `updateNSView` | Rebuild only when `VisualEffectBackground.Structure` changes; recolour in place | Every tint/opacity slider tick destroyed and recreated a GPU-backed `NSVisualEffectView` |
| Retaining the freshly rasterized icon bitmap after `cacheIcon` | Keep the PNG-backed image `cacheIcon` returns | A bitmap is 160 KB (200×200×4) per icon and not lazy; the PNG form decodes only what is drawn. Cold load measured 89 MB vs 52 MB warm for 228 apps; with the fix ~60 MB |
| Decoding every cached icon at a smaller size up front (thumbnails) | Leave warm icons PNG-backed and lazy | ImageIO thumbnails decode eagerly: 128 px for all 228 apps measured 61 MB vs 52 MB with lazy full-size PNGs |
| Judging a cached icon by the `.app` folder's mtime alone, or force-decoding on every write inside a bundle | `IconCacheManager.cachedIconStatus`, which compares the file the icon actually comes from | The mtime does not move when an icon is rewritten in place, so launches and the sweep never noticed; forcing a decode instead cost one for every app that writes to its own `Resources` |
