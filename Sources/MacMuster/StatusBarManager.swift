import Foundation
import AppKit
import UniformTypeIdentifiers

// Inherits NSObject so it can be a valid NSMenuItem/NSStatusBarButton target-action receiver
// and so StatusBarManagerTests can call `.responds(to:)` (an NSObjectProtocol member).
@MainActor
class StatusBarManager: NSObject {
    static let shared = StatusBarManager()
    private var statusItem: NSStatusItem?
    private weak var appModel: AppModel?
    // Deliberately NOT assigned to `statusItem.menu` directly — doing so makes AppKit pop up that
    // menu on *every* click (left and right), and the button's own target/action never fires at
    // all. Instead, `statusItemClicked` below inspects which mouse button was pressed and only
    // attaches/pops this menu for a right-click, so a left-click reaches `toggleWindow()`.
    private var rightClickMenu: NSMenu?
    private override init() {}

    func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        refreshMenuBarIcon()

        let menu = NSMenu()

        let toggleItem = NSMenuItem(title: String(localized: "Show MacMuster"), action: #selector(showWindow), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(NSMenuItem.separator())

        let exportItem = NSMenuItem(title: String(localized: "Export Backup"), action: #selector(exportBackup), keyEquivalent: "")
        exportItem.target = self
        menu.addItem(exportItem)

        let restoreItem = NSMenuItem(title: String(localized: "Restore Backup"), action: #selector(restoreBackup), keyEquivalent: "")
        restoreItem.target = self
        menu.addItem(restoreItem)

        let smartFoldersItem = NSMenuItem(title: String(localized: "Smart Folders"), action: #selector(showSmartFolders), keyEquivalent: "")
        smartFoldersItem.target = self
        menu.addItem(smartFoldersItem)

        let updateItem = NSMenuItem(title: String(localized: "Check for Updates…"), action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: String(localized: "Settings"), action: #selector(showSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: String(localized: "Quit MacMuster"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        rightClickMenu = menu
    }

    func setAppModel(_ model: AppModel) {
        appModel = model
    }

    func refreshMenuBarIcon() {
        guard let iconURL = Bundle.main.url(forResource: "MacMusterMenuBarTemplate", withExtension: "png"),
              let menuBarIcon = NSImage(contentsOf: iconURL) else { return }
        menuBarIcon.isTemplate = true
        menuBarIcon.size = NSSize(width: 18, height: 18)
        guard let button = statusItem?.button else { return }
        button.image = menuBarIcon
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(statusItemClicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    @objc private func statusItemClicked() {
        guard NSApp.currentEvent?.type == .rightMouseUp, let button = statusItem?.button else {
            toggleWindow()
            return
        }
        // Attach the menu only for this click, then detach it again — if it stayed attached,
        // the *next* left-click would also show it instead of reaching toggleWindow().
        statusItem?.menu = rightClickMenu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    @objc func toggleWindow() {
        // Toggle launcher visibility on menu bar button click
        if OverlayWindowManager.shared.isWindowVisible {
            hideWindow()
        } else {
            showWindow()
        }
    }
    
    @objc func showWindow() {
        OverlayWindowManager.shared.show()
    }
    
    func hideWindow() {
        OverlayWindowManager.shared.hide()
    }
    
    @objc func exportBackup() {
        Task { @MainActor in
            switch await BackupManager.shared.export() {
            case .saved(let url):
                NSAlert.showInfo(String(localized: "Export Complete"), String(localized: "Backup saved to:\n\(url.path)"))
            case .failed:
                NSAlert.showError(String(localized: "Export Failed"), String(localized: "The backup could not be written to the chosen location."))
            case .cancelled:
                break
            }
        }
    }

    @objc func restoreBackup() {
        let jsonType = UniformTypeIdentifiers.UTType.json

        let openPanel = NSOpenPanel()
        openPanel.allowedContentTypes = [jsonType]
        openPanel.canChooseFiles = true
        openPanel.canChooseDirectories = false
        openPanel.prompt = String(localized: "Open")
        openPanel.title = String(localized: "Restore MacMuster Backup")

        guard SystemUIGuard.allows("restore open panel"),
              openPanel.runModal() == .OK, let url = openPanel.url else { return }

        Task { @MainActor in await self.restoreBackup(from: url) }
    }

    private func restoreBackup(from url: URL) async {
        // A MacMuster backup is tried first since it's the common case; a file that isn't one
        // (wrong shape, missing checksum wrapper) falls through to the Launchie import format
        // rather than being rejected outright.
        if let preview = await BackupManager.shared.restore(from: url) {
            restoreMacMusterBackup(preview)
            return
        }

        if let preview = await LaunchieImporter.shared.parseOffMain(from: url) {
            importLaunchieBackup(preview)
            return
        }

        NSAlert.showError(String(localized: "Invalid Archive"), String(localized: "The selected file is not a valid MacMuster or Launchie backup."))
    }

    /// Every restore and import goes through the preview, even when no app is missing: applying
    /// one replaces all folders (and, for a MacMuster backup, every setting) with no undo, so a
    /// single click on a file must never do that unannounced. The current setup is snapshotted
    /// before anything is written, and the restore is refused if that snapshot cannot be saved.
    private func restoreMacMusterBackup(_ preview: BackupManager.BackupPreview) {
        let skippedCount = preview.missingAppPaths.count
        let previewPanel = RestorePreviewPanel(
            folderCount: preview.folderCount,
            appCount: preview.validAppPaths.count,
            missingCount: skippedCount,
            missingPaths: preview.missingAppPaths.sorted(),
            changes: BackupManager.shared.restoreChanges(for: preview)
        )
        Task { @MainActor in
            guard await previewPanel.runModal() == .OK,
                  let snapshot = await self.saveSnapshotOrExplain() else { return }
            await BackupManager.shared.apply(preview: preview)
            self.appModel?.reloadAfterRestore()
            let message = skippedCount == 0
                ? String(localized: "All data restored. Your previous setup was saved to \(snapshot.path).")
                : String(localized: "Data restored. \(skippedCount) app(s) skipped (no longer on disk). Your previous setup was saved to \(snapshot.path).")
            NSAlert.showInfo(String(localized: "Restore Complete"), message)
        }
    }

    private func importLaunchieBackup(_ preview: LaunchieImporter.ImportPreview) {
        let skippedCount = preview.missingCount
        let previewPanel = RestorePreviewPanel(
            folderCount: preview.folderCount,
            appCount: preview.appCount,
            missingCount: skippedCount,
            missingPaths: preview.missingPaths,
            changes: [.folders]
        )
        Task { @MainActor in
            guard await previewPanel.runModal() == .OK,
                  let snapshot = await self.saveSnapshotOrExplain() else { return }
            LaunchieImporter.shared.apply(preview: preview)
            self.appModel?.reloadAfterRestore()
            let message = skippedCount == 0
                ? String(localized: "Folders imported from Launchie. Your previous setup was saved to \(snapshot.path).")
                : String(localized: "Folders imported. \(skippedCount) app(s) skipped (no longer on disk). Your previous setup was saved to \(snapshot.path).")
            NSAlert.showInfo(String(localized: "Import Complete"), message)
        }
    }

    /// Saves the pre-restore snapshot, or tells the user why nothing was restored.
    private func saveSnapshotOrExplain() async -> URL? {
        if let snapshot = await BackupManager.shared.savePreRestoreSnapshot() { return snapshot }
        NSAlert.showError(String(localized: "Couldn't Save Current Setup"),
                          String(localized: "MacMuster could not save a copy of your current setup, so nothing was restored."))
        return nil
    }

    @objc func checkForUpdates() {
        guard appModel?.settings.updateCheckEnabled == true else {
            NSAlert.showInfo(String(localized: "Update Checks Are Off"),
                             String(localized: "MacMuster stays offline unless you turn on \"Check for updates\" in Settings > General."))
            return
        }
        UpdateChecker.shared.checkManually()
    }

    @objc func showSettings() {
        SettingsWindowManager.shared.show()
    }

    @objc func showSmartFolders() {
        guard let appModel else { return }
        SmartFoldersWizardWindow.shared.show(appModel: appModel)
    }

    @objc func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
