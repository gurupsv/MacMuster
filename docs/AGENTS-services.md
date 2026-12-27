# Services — file map

Root rules live in [`../AGENTS.md`](../AGENTS.md). Everything here is non-UI logic; the zero-network, no-logging, off-main-actor and `PreferencesStore`-only rules apply with full force.

```
Sources/MacMuster/Services/
├── ApplicationScanner.swift     # Scanning + custom-dir validation (nonisolated, Sendable)
├── ApplicationService.swift     # App launching (async NSWorkspace.openApplication only, via injectable `opener`)
├── ApplicationSorter.swift      # Sort options, drag reorder, drop zones (pure functions)
├── BackupManager.swift          # Backup container + checksum, icon-pack whitelist + PNG check, pre-restore snapshot, restore disclosure, async I/O
├── RestorePreviewPanel.swift    # Restore-preview modal
├── LaunchieImporter.swift       # Import from the Launchie export format
├── FolderStore.swift            # Folder CRUD
├── IconService.swift            # Rasterizing, folder composites, bounded decode task groups
├── IconCacheManager.swift       # Memory + disk icon cache (~/Library/Caches/MacMuster/icons-v4)
├── PreferencesStore.swift       # UserDefaults accessor (exception: RecentAppsTracker); private Keys enum; schema migrations
├── ActivationManager.swift      # Global hotkey + hot corner; `HotCorner`, `HotkeyFormatter`
├── RecentAppsTracker.swift / RecentlyUpdatedTracker.swift / RunningAppTracker.swift
├── UpdateChecker.swift          # Opt-in release check (the only network code) — see Security & privacy contract
├── DirectoryWatcher.swift       # FSEvents install/remove detection; icon-relevant in-bundle writes (`affectsAppIcon`) → debounced, fingerprint-gated icon refresh of that app and any apps nested in it, other in-bundle churn dropped (`handleEvents`). Directory-only events become scopes (`noteDirectoryChanges`); a watcher-driven rescan force-refreshes only catalogued apps under a scope whose bundle inode changed since the recorded baseline (`bundleFileNumbers`), never their unchanged siblings. Launch refresh is separate and staleness-gated (`LibraryScanState.refreshIconIfStaleTask`). Lifetime: the stream retains a `CallbackTarget` holding the watcher weakly, so a late callback never touches a freed watcher; `stop()` drains the queue except when called on it (from a callback), and `deinit` queues teardown instead of draining, since the last release can happen on the watcher's own queue
├── SmartFolderCatalog.swift     # 9 predefined categories (displayName + rawValue) + `sanitizedFolders` untrusted-input guard
├── SmartFolderAssigner.swift    # pure 3-tier classifier → `SmartFolderPlan` (bundle ID → vendor → name)
├── BundleInfoReader.swift       # off-main `Info.plist` → `BundleInfo` (size-capped, fails soft)
├── BoundedFileReader.swift      # capped `FileHandle` read for user-opened import files (`ImportLimits`)
├── SmartFolderPlanBuilder.swift # main-actor build: candidates → bundle read → classify
├── DragAutoScroll.swift         # pure velocity/clamp curve for scrolling the grid while dragging near its top/bottom
├── ScrollEdgeEffect.swift       # row fade/shrink/blur near scroll edges (pure curve + modifier)
├── SmartFoldersAnimation.swift  # pure "apps grouping" motion math + CPU/thermal/reduce-motion gate
├── SystemUIGuard.swift          # Traps a debug test run before it can raise system UI (modals, panels, real launches)
└── AlertHelper.swift            # NSAlert.showError/showInfo via injectable AlertPresenter.handler (tests record, never show)
```

When you add a file here, add its line above in the same change.
