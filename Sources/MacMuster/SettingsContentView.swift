import ServiceManagement
import SwiftUI

// MARK: - Settings Content View

struct SettingsContentView: View {
    @Bindable var appModel: AppModel
    @State private var selectedSection: SettingsSection = .general
    @State private var showRefreshComplete = false
    @State private var showRefreshConfirmation = false
    @State private var showInDock = true

    private var appVersionString: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    var body: some View {
        HStack(spacing: 0) {
            // Sidebar
            settingsSidebar
                .frame(width: SettingsLayoutMetrics.sidebarWidth)
            
            // Divider
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(width: 1)
            
            // Content area
            ZStack {
                VStack(spacing: 0) {
                    settingsHeader
                    settingsContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    settingsFooter
                }

                // Toast notification for refresh completion
                if showRefreshComplete {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text("Apps refreshed")
                                .font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .cornerRadius(6)
                        .shadow(radius: 2)

                        Spacer()
                    }
                    .padding(16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    
    // MARK: - Sidebar
    
    private var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            Text("Settings")
                .font(.system(size: 18, weight: .bold))
                .padding(.horizontal, SettingsLayoutMetrics.sidebarHeaderPaddingHorizontal)
                .padding(.vertical, SettingsLayoutMetrics.sidebarHeaderPaddingVertical)
            
            // Section list - only show enabled sections
            ScrollView {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sidebarSectionSpacing) {
                    ForEach(getVisibleSections()) { section in
                        settingsSectionButton(section)
                    }
                }
                .padding(.vertical, 4)
            }
            
            Spacer()
            
            // Version info
            VStack(alignment: .leading, spacing: 2) {
                Text("Version \(appVersionString)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("Mac App Manager")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, SettingsLayoutMetrics.sidebarVersionPaddingHorizontal)
            .padding(.bottom, SettingsLayoutMetrics.sidebarVersionPaddingBottom)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
    
    private func getVisibleSections() -> [SettingsSection] {
        SettingsSection.allCases
    }
    
    private func settingsSectionButton(_ section: SettingsSection) -> some View {
        HStack(spacing: 10) {
            Image(systemName: section.icon)
                .font(.system(size: 13))
                .frame(width: 20)
            
            Text(section.title)
                .font(.system(size: 13))
        }
        .foregroundStyle(selectedSection == section ? .white : Color(nsColor: .labelColor))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SettingsLayoutMetrics.sidebarSectionPaddingHorizontal)
        .padding(.vertical, SettingsLayoutMetrics.sidebarSectionPaddingVertical)
        .background(
            RoundedRectangle(cornerRadius: SettingsLayoutMetrics.sidebarSectionCornerRadius)
                .fill(selectedSection == section ? Color.blue : Color.clear)
        )
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.15)) {
                selectedSection = section
            }
        }
        .padding(.horizontal, 8)
    }
    
    // MARK: - Header
    
    private var settingsHeader: some View {
        HStack {
            Text(selectedSection.title)
                .font(.system(size: 22, weight: .semibold))
            
            Spacer()
            
            Button(action: { SettingsWindowManager.shared.hide() }) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 24, height: 24)
                    .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, SettingsLayoutMetrics.headerPaddingHorizontal)
        .padding(.vertical, SettingsLayoutMetrics.headerPaddingVertical)
    }
    
    // MARK: - Content
    
    private var settingsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionSpacing) {
                switch selectedSection {
                case .general:
                    GeneralSettingsPanel(appModel: appModel, showRefreshComplete: $showRefreshComplete)
                case .activation:
                    ActivationSettingsPanel(appModel: appModel)
                case .appearance:
                    AppearanceSettingsPanel(appModel: appModel)
                case .hiddenApps:
                    HiddenAppsSettingsPanel(appModel: appModel)
case .appDirectories:
                     AppDirectoriesSettingsPanel(appModel: appModel)
                  case .dock:
                      DockSettingsPanel(showInDock: $showInDock)
                  case .folders:
                      FoldersSettingsPanel(appModel: appModel)
                  case .backup:
                      BackupSettingsPanel()
                 }
            }
            .padding(.horizontal, SettingsLayoutMetrics.contentPaddingHorizontal)
            .padding(.vertical, SettingsLayoutMetrics.contentPaddingVertical)
        }
    }
    
    // MARK: - Footer
    
    private var settingsFooter: some View {
        HStack {
            Spacer()
            Button("Done") {
                SettingsWindowManager.shared.hide()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, SettingsLayoutMetrics.footerPaddingHorizontal)
        .padding(.vertical, SettingsLayoutMetrics.footerPaddingVertical)
    }
}

// MARK: - Settings Section Enum
enum SettingsSection: String, CaseIterable, Identifiable {
     case general
     case activation
     case appearance
     case hiddenApps
     case appDirectories
     case dock
     case folders
     case backup

     var id: String { rawValue }

     var title: String {
         switch self {
         case .general: return "General"
         case .activation: return "Activation"
         case .appearance: return "Appearance"
         case .hiddenApps: return "Hidden Apps"
         case .appDirectories: return "App Directories"
         case .dock: return "Dock"
         case .folders: return "Folders"
         case .backup: return "Backup & Restore"
         }
     }

     var icon: String {
         switch self {
         case .general: return "gearshape"
         case .activation: return "keyboard"
         case .appearance: return "paintpalette"
         case .hiddenApps: return "eye.slash"
         case .appDirectories: return "folder.badge.plus"
         case .dock: return "rectangle.on.rectangle"
         case .folders: return "folder"
         case .backup: return "clock.arrow.circlepath"
         }
     }
}
// MARK: - General Settings Panel

struct GeneralSettingsPanel: View {
    @Bindable var appModel: AppModel
    @Binding var showRefreshComplete: Bool
    @State private var startAtLogin = false
    @State private var startAtLoginError: String?
    @State private var isRefreshing = false
    @State private var showRefreshConfirmation = false
    
    /// Result of the last update check, so the Updates section answers "is there one?" without
    /// waiting for the launcher banner.
    @ViewBuilder
    private func updateStatusRow() -> some View {
        let checker = UpdateChecker.shared
        HStack(spacing: 8) {
            if let release = checker.availableRelease {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                Text("MacMuster \(release.version) is available")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                Button("View Release") { checker.openReleasePage() }
            } else {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary)
                Text(checker.lastCheckDate == nil
                     ? String(localized: "Not checked yet")
                     : String(localized: "You're up to date"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(SettingsLayoutMetrics.sectionContentPadding)
        .background(Color(nsColor: .textBackgroundColor))
        .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
    }

    /// When the last check ran and when the next one becomes due, so the refresh timeline is visible
    /// without waiting for the banner. "Due" is not "runs": checks only happen at launch or when the
    /// opt-in is switched on, never on a timer, so the time is labelled "Next Check Due" and, once it
    /// has passed (or when no check has succeeded yet), the row says "At Next Launch" — never a
    /// past timestamp. The timeline ticks once, just after the due time, so a window left open
    /// flips exactly then instead of polling and lagging by up to a polling interval.
    @ViewBuilder
    private func updateScheduleRow() -> some View {
        let checker = UpdateChecker.shared
        let lastCheck = checker.lastCheckDate
        let now = Date()
        // +1 s: the flip must land strictly after the due instant, where `isCheckDue` is true even
        // after floating-point rounding of `lastCheck + interval`.
        let flipDates = [now] + (UpdateChecker.scheduledCheckDate(lastCheck: lastCheck, now: now)
            .map { [$0.addingTimeInterval(1)] } ?? [])
        TimelineView(.explicit(flipDates)) { timeline in
            VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                HStack(spacing: 8) {
                    Text("Last Update Check")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let lastCheck {
                        Text(lastCheck, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                            .font(.system(size: 12))
                    } else {
                        Text("Never")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                // One element per row, so VoiceOver reads "Last Update Check, Dec 3, 6:50 PM".
                .accessibilityElement(children: .combine)
                HStack(spacing: 8) {
                    Text("Next Check Due")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let nextCheck = UpdateChecker.scheduledCheckDate(lastCheck: lastCheck, now: timeline.date) {
                        Text(nextCheck, format: .dateTime.year().month(.abbreviated).day().hour().minute())
                            .font(.system(size: 12))
                    } else {
                        Text("At Next Launch")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(SettingsLayoutMetrics.sectionContentPadding)
        .background(Color(nsColor: .textBackgroundColor))
        .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionSpacing) {
            // Startup section
            settingsSection(title: "Startup") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Start at Login")
                                .font(.system(size: 14, weight: .medium))
                            Text("Automatically launch MacMuster when you log in")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $startAtLogin)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .onChange(of: startAtLogin) { _, newValue in
                                updateStartAtLogin(newValue)
                            }
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                    
                    if let startAtLoginError {
                        Text(startAtLoginError)
                            .font(.system(size: 12))
                            .foregroundStyle(.red)
                            .padding(.horizontal, SettingsLayoutMetrics.errorPaddingHorizontal)
                            .padding(.bottom, SettingsLayoutMetrics.errorPaddingBottom)
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }
            .onAppear {
                startAtLogin = SMAppService.mainApp.status == .enabled
            }
            
            settingsSection(title: "Updates") {
                @Bindable var settings = appModel.settings
                HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                    VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        Text("Check for updates")
                            .font(.system(size: 14, weight: .medium))
                        Text("Once a day, ask GitHub whether a newer release exists. This is MacMuster's only network access; it sends no personal data and is off by default.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $settings.updateCheckEnabled)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                .padding(SettingsLayoutMetrics.sectionContentPadding)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)

                if settings.updateCheckEnabled {
                    updateStatusRow()
                    updateScheduleRow()
                }
            }

            // Launch Animation section
            settingsSection(title: "Launch Animation") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Animation Enabled")
                                .font(.system(size: 14, weight: .medium))
                            Text("Plays a zoom animation when the launcher appears. Always plays on first launch.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $appModel.launchAnimationEnabled)
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                    
                    Divider()
                    
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Animation Direction")
                                .font(.system(size: 14, weight: .medium))
                            Text("Choose how the launcher animates when it appears")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker("", selection: $appModel.launchAnimationDirection) {
                            ForEach(SettingsAppearance.LaunchAnimationDirection.allCases, id: \.self) { dir in
                                Text(dir.displayName).tag(dir)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 240)
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }
            
            // Folders section
            settingsSection(title: "Folders") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Show Folders First")
                                .font(.system(size: 14, weight: .medium))
                            Text("When enabled, folder icons appear at the top of the app list")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $appModel.showFoldersFirst)
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
              }
              
              // Press Feedback section
              settingsSection(title: "Press Feedback") {
                  VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                      HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                          VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                              Text("Press Feedback")
                                  .font(.system(size: 14, weight: .medium))
                              Text("When enabled, app icons animate when pressed")
                                  .font(.system(size: 12))
                                  .foregroundStyle(.secondary)
                          }
                          Spacer()
                          Toggle("", isOn: $appModel.pressFeedbackEnabled)
                              .toggleStyle(.switch)
                              .labelsHidden()
                      }
                  }
                  .padding(SettingsLayoutMetrics.sectionContentPadding)
                  .background(Color(nsColor: .textBackgroundColor))
                  .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
              }
              
              // Recent Apps section
             settingsSection(title: "Recent Apps") {
                 VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                     HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                         VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                             Text("Show Recent Apps")
                                 .font(.system(size: 14, weight: .medium))
                             Text("When enabled, recent applications are displayed in the launcher")
                                 .font(.system(size: 12))
                                 .foregroundStyle(.secondary)
                         }
                         Spacer()
                         Toggle("", isOn: $appModel.showRecentApps)
                             .toggleStyle(.switch)
                             .labelsHidden()
                     }
                 }
                 .padding(SettingsLayoutMetrics.sectionContentPadding)
                 .background(Color(nsColor: .textBackgroundColor))
                 .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
             }
             
             // App Management section
            settingsSection(title: "App Management") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Refresh Apps")
                                .font(.system(size: 14, weight: .medium))
                            Text("Scan for newly installed or removed applications, and rebuild all app icons from scratch")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            showRefreshConfirmation = true
                        } label: {
                            HStack(spacing: SettingsLayoutMetrics.buttonSpacing) {
                                if isRefreshing {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                }
                                Text(isRefreshing ? "Refreshing..." : "Refresh Now")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isRefreshing)
                    }
                    
                    Divider()
                    
                    HStack {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Auto Refresh")
                                .font(.system(size: 14, weight: .medium))
                            Text("Automatically scan for new apps at regular intervals")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Picker(selection: $appModel.refreshInterval, label: EmptyView()) {
                            Text("5 minutes").tag(TimeInterval(300))
                            Text("15 minutes").tag(TimeInterval(900))
                            Text("30 minutes").tag(TimeInterval(1800))
                            Text("1 hour").tag(TimeInterval(3600))
                        }
                        .fixedSize()
                        .labelsHidden()
                        .onChange(of: appModel.refreshInterval) { _, _ in
                            appModel.setRefreshInterval(appModel.refreshInterval)
                        }
                    }
                }
                .padding(SettingsLayoutMetrics.sectionContentPadding)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }


        }
        .alert("Refresh All Apps?", isPresented: $showRefreshConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Refresh", role: .destructive) {
                Task {
                    await MainActor.run {
                        isRefreshing = true
                    }
                    await appModel.refreshDisplayOrder(reason: .userRequested)
                    await MainActor.run {
                        isRefreshing = false
                        showRefreshComplete = true
                    }
                    // Hold the toast long enough to be seen; clearing it in the same tick meant it
                    // never rendered.
                    try? await Task.sleep(nanoseconds: WindowMetrics.refreshToastNanoseconds)
                    await MainActor.run {
                        showRefreshComplete = false
                    }
                }
            }
        } message: {
            Text("This will scan for new/removed applications and rebuild all app icons from scratch. This may take a while.")
        }
    }

    private func settingsSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionContentSpacing) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
            content()
        }
    }
    
    private func updateStartAtLogin(_ isEnabled: Bool) {
        startAtLoginError = nil
        
        do {
            if isEnabled {
                if SMAppService.mainApp.status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            startAtLoginError = error.localizedDescription
            startAtLogin = SMAppService.mainApp.status == .enabled
        }
    }
}

// MARK: - Glow Effect Settings Panel

struct GlowSettingsPanel: View {
    @Bindable var appModel: AppModel
    
    // Available colors for glow effect
    private let availableColors = [
        ("White", Color.white),
        ("Black", Color.black),
        ("Orange", Color(red: 1.0, green: 0.34, blue: 0.2)),
        ("Blue", Color(red: 0.2, green: 0.4, blue: 1.0)),
        ("Pink", Color(red: 1.0, green: 0.2, blue: 0.4)),
        ("Green", Color(red: 0.2, green: 1.0, blue: 0.34)),
        ("Cyan", Color(red: 0.2, green: 1.0, blue: 0.96)),
        ("Yellow", Color(red: 1.0, green: 0.96, blue: 0.2))
    ]
    
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionSpacing) {
            // Glow effect toggle
            settingsSection(title: "Glow Effect") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Enable Glow")
                                .font(.system(size: 14, weight: .medium))
                            Text("Show glowing edges around the overlay window")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: $appModel.glowEnabled)
                            .toggleStyle(.switch)
                            .labelsHidden()
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }
            
            // Color selection
            settingsSection(title: "Glow Color") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Select Glow Color")
                                .font(.system(size: 14, weight: .medium))
                            Text("Choose the color for the overlay window edges")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        
                        HStack(spacing: 8) {
                            ForEach(availableColors, id: \.0) { name, color in
                                Button(action: { appModel.glowColor = color }) {
                                    Circle()
                                        .fill(color)
                                        .frame(width: 24, height: 24)
                                        .overlay(
                                            Circle()
                                                .stroke(appModel.glowColor == color ? Color.accentColor : Color.secondary.opacity(0.3), lineWidth: appModel.glowColor == color ? 2 : 1)
                                        )
                                        // Non-color selection cue (G-2): a checkmark badge so the
                                        // active swatch is legible even when the swatch color itself
                                        // (e.g. white-on-white) makes a stroke-only cue hard to see.
                                        .overlay {
                                            if appModel.glowColor == color {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 12))
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, .black.opacity(0.55))
                                            }
                                        }
                                }
                                .buttonStyle(.plain)
                                .help(name)
                                .accessibilityLabel(name)
                                .accessibilityAddTraits(appModel.glowColor == color ? [.isButton, .isSelected] : .isButton)
                            }

                            Divider().frame(height: 20)

                            // D-5: system color well lets users pick any color, not just the 8 swatches.
                            // appModel.glowColor already round-trips through parseColor/getHexColorValue.
                            ColorPicker("", selection: $appModel.glowColor, supportsOpacity: false)
                                .labelsHidden()
                                .frame(width: 24, height: 24)
                                .help("Custom color")
                                .accessibilityLabel("Custom glow color")
                        }
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }
            
            // Intensity slider
            settingsSection(title: "Glow Intensity") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Intensity")
                                .font(.system(size: 14, weight: .medium))
                            HStack(spacing: 4) {
                                Text("Glow strength:")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Text("\(Int(appModel.glowIntensity * 100))%")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.primary)
                            }
                        }
                        Spacer()
                        
                        Slider(value: $appModel.glowIntensity, in: 0...1) { _ in
                            // Intensity is clamped in AppModel
                        }
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }
            
            // Width slider
            settingsSection(title: "Glow Width") {
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                            Text("Width")
                                .font(.system(size: 14, weight: .medium))
                            HStack(spacing: 4) {
                                Text("Glow spread:")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Text("\(Int(appModel.glowWidth))pt")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.primary)
                            }
                        }
                        Spacer()
                        
                        Slider(value: $appModel.glowWidth, in: 5...40) { _ in
                            // Width is clamped in AppModel
                        }
                        .frame(width: 180)
                    }
                    .padding(SettingsLayoutMetrics.sectionContentPadding)
                }
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }
        }
    }
    
    private func settingsSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionContentSpacing) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
            content()
        }
    }
}

// MARK: - Folders Settings Panel

struct FoldersSettingsPanel: View {
    @Bindable var appModel: AppModel
    @State private var searchText: String = ""
    @State private var showCreateFolder: Bool = false
    @State private var newFolderName: String = ""
    
    private var filteredFolders: [AppFolder] {
        if searchText.isEmpty {
            return appModel.folders
        }
        let lower = searchText.lowercased()
        return appModel.folders.filter {
            $0.name.lowercased().contains(lower)
        }
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionSpacing) {
            // Header
            HStack {
                Text("Folder Management")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(String(localized: "\(appModel.folders.count) folders"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Button {
                    SmartFoldersWizardWindow.shared.show(appModel: appModel)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 12))
                        Text(String(localized: "Smart Folders Wizard"))
                    }
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            
            Text("Manage your folders - rename, delete, or create new ones.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            
            // Search bar
            HStack(spacing: LayoutMetrics.searchPadding) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.body)
                TextField("Search folders...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.body)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, LayoutMetrics.searchPadding)
            .padding(.vertical, LayoutMetrics.searchPadding)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: LayoutMetrics.searchCornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: LayoutMetrics.searchCornerRadius)
                    .stroke(Color.white.opacity(0.1), lineWidth: 1)
            )
            
            if appModel.folders.isEmpty {
                Text("No folders created yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, SettingsLayoutMetrics.hiddenAppsListPaddingVertical)
            } else {
                // Folders list
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(filteredFolders) { folder in
                            FolderRow(folderId: folder.id, appModel: appModel)
                        }
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                }
            }
            
            // Create folder button
            HStack {
                Spacer()
                Button {
                    newFolderName = ""
                    showCreateFolder = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 12))
                        Text("Create New Folder")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: .controlBackgroundColor))
                    )
                }
                .buttonStyle(.plain)
                .disabled(appModel.currentFolderId != nil)
            }
        }
    }
}

// MARK: - Folder Row
struct FolderRow: View {
    let folderId: String
    @Bindable var appModel: AppModel
    /// Read live from the model: `AppFolder ==` compares ids only, so SwiftUI's field-wise diff of a
    /// stored `let folder` saw a renamed folder as unchanged and skipped re-rendering the row.
    private var folder: AppFolder {
        appModel.folders.first { $0.id == folderId }
            ?? AppFolder(name: "", appPaths: [])
    }
    @State private var isEditing: Bool = false
    @State private var editedName: String = ""
    @State private var showDeleteAlert: Bool = false
    @State private var showContents: Bool = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                // Folder icon
                Image(systemName: "folder")
                    .font(.system(size: 24))
                    .foregroundStyle(.yellow)
                    .frame(width: 28, height: 24)
                
                VStack(alignment: .leading, spacing: 4) {
                    // Folder name
                    HStack {
                        if isEditing {
                            TextField("Folder name", text: $editedName)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    isEditing = false
                                    if !editedName.isEmpty {
                                        appModel.renameFolder(folderId: folder.id, newName: editedName)
                                    }
                                }
                                .onAppear {
                                    editedName = folder.name
                                }
                        } else {
                            Text(folder.name)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                        }
                    }
                    
                    // App count
                    HStack {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 10))
                        Text(String(localized: "\(folder.appPaths.count) app\(folder.appPaths.count == 1 ? "" : "s")"))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                
                Spacer()
                
                // Expand contents button
                Button {
                    showContents.toggle()
                } label: {
                    Image(systemName: showContents ? "chevron.down" : "chevron.right")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                
                // Edit button
                Button {
                    isEditing = true
                    editedName = folder.name
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                
                // Delete button
                Button {
                    showDeleteAlert = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .alert("Delete Folder", isPresented: $showDeleteAlert) {
                    Button("Cancel", role: .cancel) { }
                    Button("Delete", role: .destructive) {
                        appModel.deleteFolder(folderId: folder.id)
                    }
                } message: {
                    Text(String(localized: "Are you sure you want to delete the folder \"\(folder.name)\"? This cannot be undone."))
                }
            }
            
            if showContents && !folder.appPaths.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Divider()
                    ForEach(folder.appPaths, id: \.self) { appPath in
                        HStack {
                            Text((appPath as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: ""))
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(role: .destructive) {
                                appModel.moveAppToRoot(appPath, folderId: folder.id)
                            } label: {
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Placeholder Panels

struct AppearanceSettingsPanel: View {
    @Bindable var appModel: AppModel

    private static let curatedFontFamilies: [String] = [
        "SF Pro", "SF Pro Rounded", "Helvetica Neue", "Gill Sans",
        "Avenir", "Futura", "Optima", "Palatino",
        "Georgia", "American Typewriter", "Verdana"
    ]
    
    private let fontWeights = [
        ("Light", "light"),
        ("Regular", "normal"),
        ("Bold", "bold")
    ]
    
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            // Glow Effect section (before Font)
            GlowSettingsPanel(appModel: appModel)
            
            Divider()
            
            // Font section
            settingsSection(title: "Font") {
                VStack(alignment: .leading, spacing: 14) {
                    // Font Family
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Font Family")
                            .font(.system(size: 14, weight: .medium))
                        Picker(selection: Binding(
                            get: { appModel.fontFamily },
                            set: { appModel.fontFamily = $0 }
                        )) {
                            ForEach(Self.curatedFontFamilies, id: \.self) { font in
                                Text(font)
                                    .font(.system(size: 14, design: .default))
                                    .tag(font)
                            }
                        } label: {
                            EmptyView()
                        }
                        .pickerStyle(.menu)
                    }

                    Divider()

                    // Font Size Presets
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Font Size")
                            .font(.system(size: 14, weight: .medium))
                        Picker(selection: $appModel.fontSize) {
                            Text("Small (12px)").tag(12.0)
                            Text("Medium (14px)").tag(14.0)
                            Text("Large (16px)").tag(16.0)
                            Text("Extra Large (18px)").tag(18.0)
                        } label: {
                            EmptyView()
                        }
                        .pickerStyle(.menu)
                    }

                    Divider()

                    // Font Weight
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Font Weight")
                            .font(.system(size: 14, weight: .medium))
                        Picker(selection: $appModel.fontWeight) {
                            ForEach(fontWeights, id: \.1) { weight in
                                Text(weight.0)
                                    .font(.system(size: 14, weight: weightFromString(weight.1)))
                                    .tag(weight.1)
                            }
                        } label: {
                            EmptyView()
                        }
                        .pickerStyle(.menu)
                    }
                }
                .padding(SettingsLayoutMetrics.sectionContentPadding)
                .background(Color(nsColor: .textBackgroundColor))
                .cornerRadius(SettingsLayoutMetrics.sectionContentCornerRadius)
            }
            
            // Layout section
            settingsSection(title: "Layout") {
                VStack(alignment: .leading, spacing: 14) {
                    // Column Count
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Column Count")
                                .font(.system(size: 14, weight: .medium))
                            Spacer()
                            Text("\(appModel.columnCount)")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.blue)
                        }
                        Text("Number of columns in the app grid")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        
                        Slider(value: Binding(
                            get: { Double(appModel.columnCount) },
                            set: { newValue in
                                appModel.setColumnCount(Int(newValue.rounded()))
                            }
                        ), in: Double(LayoutMetrics.minColumnCount)...Double(LayoutMetrics.maxColumnCount), step: 1)
                    }
                    
                    Divider()
                    
                    // Icon Size
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Icon Size")
                                .font(.system(size: 14, weight: .medium))
                            Spacer()
                            Text(appModel.iconSize.rawValue.uppercased())
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.blue)
                        }
                        Picker(selection: $appModel.iconSize) {
                            ForEach(IconSize.allCases, id: \.self) { size in
                                Text(size.rawValue.capitalized)
                                    .tag(size)
                            }
                        } label: {
                            EmptyView()
                        }
                        .pickerStyle(.segmented)
                         .onChange(of: appModel.iconSize) { _, _ in
                             appModel.setIconSize(appModel.iconSize)
                         }
                     }
                     
                     Divider()
                     
                     // Overlay Opacity section
                     VStack(alignment: .leading, spacing: 4) {
                         HStack {
                             Text("Overlay Opacity")
                                 .font(.system(size: 14, weight: .medium))
                             Spacer()
                             Text("\(Int(appModel.overlayOpacity * 100))%")
                                 .font(.system(size: 12, weight: .semibold))
                                 .foregroundStyle(.blue)
                         }
                         Text("Window transparency level")
                             .font(.system(size: 12))
                             .foregroundStyle(.secondary)
                         
                          Slider(value: $appModel.overlayOpacity, in: GlowMetrics.overlayOpacityMin...GlowMetrics.overlayOpacityMax, step: GlowMetrics.overlayOpacityStep) { _ in
                              // Opacity is clamped in AppModel
                          }
                      }
                      
                      Divider()
                      
                      // Presentation Mode section
                      VStack(alignment: .leading, spacing: 4) {
                          HStack {
                              Text("Presentation Mode")
                                  .font(.system(size: 14, weight: .medium))
                              Spacer()
                              Text(appModel.presentationMode.rawValue.capitalized)
                                  .font(.system(size: 12, weight: .semibold))
                                  .foregroundStyle(.blue)
                          }
                          Text("Window background style")
                              .font(.system(size: 12))
                              .foregroundStyle(.secondary)
                          
                          Picker(selection: $appModel.presentationMode) {
                              ForEach(SettingsAppearance.PresentationMode.allCases, id: \.self) { mode in
                                  Text(mode.displayName)
                                      .tag(mode)
                              }
                          } label: {
                              EmptyView()
                          }
                          .pickerStyle(.segmented)
                          .onChange(of: appModel.presentationMode) { _, _ in
                              appModel.settings.presentationMode = appModel.presentationMode
                          }
                      }
                      
                      if appModel.presentationMode == .glass {
                          @Bindable var settings = appModel.settings
                          Divider()

                          // Glass style + low-GPU mode (only meaningful for the Glass presentation)
                          VStack(alignment: .leading, spacing: 8) {
                              Text("Glass Style")
                                  .font(.system(size: 14, weight: .medium))
                              Text(SettingsAppearance.GlassStyle.liquidGlassAvailable
                                   ? "Classic frosted blur, or the Liquid Glass material"
                                   : "Liquid Glass requires macOS 26 or later")
                                  .font(.system(size: 12))
                                  .foregroundStyle(.secondary)
                              Picker("Glass Style", selection: $settings.glassStyle) {
                                  ForEach(SettingsAppearance.GlassStyle.allCases, id: \.self) { style in
                                      Text(LocalizedStringKey(style.rawValue)).tag(style)
                                  }
                              }
                              .labelsHidden()
                              .pickerStyle(.segmented)
                              .disabled(!SettingsAppearance.GlassStyle.liquidGlassAvailable)

                              Toggle("Low-GPU glass", isOn: $settings.simpleGlass)
                              Text("Replaces the live background blur with a flat translucent fill. Uses less GPU, especially on large or multiple displays.")
                                  .font(.system(size: 12))
                                  .foregroundStyle(.secondary)
                          }
                      }

                      Divider()

                      // Scroll edge effect: applies in every presentation mode, so it lives outside
                      // the Glass-only block above.
                      VStack(alignment: .leading, spacing: 8) {
                          @Bindable var settings = appModel.settings
                          Toggle("Fade apps at scroll edges", isOn: $settings.scrollEdgeEffect)
                          Text("Rows blur, shrink and fade as they scroll out of view. Turned off automatically by Low-GPU glass and Reduce Motion.")
                              .font(.system(size: 12))
                              .foregroundStyle(.secondary)
                      }

                      Divider()
                      
                      // Tint section
                      VStack(alignment: .leading, spacing: 4) {
                          HStack {
                              Text("Tint Color")
                                  .font(.system(size: 14, weight: .medium))
                              Spacer()
                          }
                          Text("Window tint color")
                              .font(.system(size: 12))
                              .foregroundStyle(.secondary)
                          
                          ColorPicker("", selection: $appModel.tintColor)
                              .labelsHidden()
                              .onChange(of: appModel.tintColor) { _, _ in
                              }
                      }
                      
                      Divider()
                      
                      // Tint Strength section
                      VStack(alignment: .leading, spacing: 4) {
                          HStack {
                              Text("Tint Strength")
                                  .font(.system(size: 14, weight: .medium))
                              Spacer()
                              Text("\(Int(appModel.tintStrength * 100))%")
                                  .font(.system(size: 12, weight: .semibold))
                                  .foregroundStyle(.blue)
                          }
                          Text("Intensity of tint overlay (0 = no tint, 1 = full tint)")
                              .font(.system(size: 12))
                              .foregroundStyle(.secondary)
                          
                        Slider(value: $appModel.tintStrength, in: 0.0...1.0, step: 0.05) { _ in
                            // Tint strength is clamped in AppModel
                        }
                    }
                    
                    // Launch Mode
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Launch Mode")
                                .font(.system(size: 14, weight: .medium))
                            Spacer()
                            Text(appModel.launchMode.rawValue)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.blue)
                        }
                        Text("How the MacMuster launcher window appears when opened")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Picker("", selection: $appModel.launchMode) {
                            ForEach(LaunchMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                  }
                 .padding(SettingsLayoutMetrics.sectionContentPadding)
                 .background(Color(nsColor: .textBackgroundColor))
                 .clipShape(RoundedRectangle(cornerRadius: SettingsLayoutMetrics.sectionContentCornerRadius))
             }
         }

    }
    
    private func settingsSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionContentSpacing) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
            content()
        }
    }
    
    private func weightFromString(_ weight: String) -> Font.Weight {
        switch weight {
        case "light": return .light
        case "normal": return .regular
        case "bold": return .bold
        default: return .regular
        }
    }
}

// MARK: - Hidden Apps Settings Panel

struct HiddenAppsSettingsPanel: View {
    @Bindable var appModel: AppModel
    @State private var searchText: String = ""
    @State private var allApps: [Application] = []
    @State private var totalHiddenCount: Int = 0

    private func recomputeFilteredApps() {
        if searchText.isEmpty {
            allApps = appModel.displayOrder
        } else {
            let lower = searchText.lowercased()
            allApps = appModel.displayOrder.filter {
                $0.name.lowercased().contains(lower)
                || $0.path.lowercased().contains(lower)
            }
        }
        totalHiddenCount = appModel.displayOrder.filter { appModel.isAppHidden($0.path) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Header
            HStack {
                Text("Hidden Apps")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(String(localized: "\(totalHiddenCount) hidden, \(appModel.displayOrder.count - totalHiddenCount) visible"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            
            Text("Apps hidden from the launcher. Toggle visibility using the checkboxes.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            
            // Show Hidden Apps toggle
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Show Hidden Apps")
                        .font(.system(size: 13, weight: .medium))
                    Text("When enabled, hidden apps are displayed in the launcher")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: $appModel.showHiddenApps)
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            
            // Search bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.body)
                TextField("Search applications...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.body)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(LayoutMetrics.searchPadding)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: LayoutMetrics.searchCornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: LayoutMetrics.searchCornerRadius)
                    .stroke(Color.white.opacity(0.1), lineWidth: 1)
            )
            
            if appModel.displayOrder.isEmpty {
                Text("No applications found.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, SettingsLayoutMetrics.hiddenAppsListPaddingVertical)
            } else {
                // All apps list with checkboxes
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(allApps) { app in
                            HiddenAppRow(appModel: appModel, app: app) {
                                appModel.toggleHiddenApp(app.path)
                            }
                        }
                    }
                    .padding(8)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(nsColor: .textBackgroundColor))
                    )
                }
            }
        }
        .onAppear { recomputeFilteredApps() }
        .onChange(of: searchText) { recomputeFilteredApps() }
        .onChange(of: appModel.displayOrder) { recomputeFilteredApps() }
        .onChange(of: appModel.hiddenAppPaths) { recomputeFilteredApps() }
    }
}

// MARK: - Hidden App Row

struct HiddenAppRow: View {
    @Bindable var appModel: AppModel
    let app: Application
    let onToggle: () -> Void
    
    var body: some View {
        HStack(spacing: 10) {
            // Checkbox
            Button(action: onToggle) {
                Image(systemName: appModel.isAppHidden(app.path) ? "checkmark.square.fill" : "square")
                    .font(.system(size: 16))
                    .foregroundStyle(appModel.isAppHidden(app.path) ? .blue : .secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            
            // App icon
            if let icon = app.icon {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 24, height: 24)
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            
            // App name
            Text(app.name)
                .font(.system(size: 13))
                .lineLimit(1)
            
            Spacer()
            
            // Category badge
            Text(categoryLabel)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color(nsColor: .textBackgroundColor).opacity(0.5), in: Capsule())
            
            // Hidden indicator
            if appModel.isAppHidden(app.path) {
                Image(systemName: "eye.slash")
                    .font(.system(size: 10))
                    .foregroundStyle(.red.opacity(0.7))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.blue.opacity(0.1) : Color.clear)
        )
        .onHover { isHovered in
            withAnimation(.easeInOut(duration: 0.1)) {
                self.isHovered = isHovered
            }
        }
    }
    
    @State private var isHovered: Bool = false
    
    private var categoryLabel: String {
        switch appModel.getCategory(for: app) {
        case .system: return "System"
        case .utilities: return "Utilities"
        case .user, .mostUsed, .recentlyLaunched, .newlyInstalled, .all: return "User"
        }
    }
}

// MARK: - App Directories Settings Panel

struct AppDirectoriesSettingsPanel: View {
    @Bindable var appModel: AppModel

    @State private var newDirectoryPath: String = ""
    @State private var showPicker = false
    @State private var searchFilter: String = ""
    @State private var showClearAllConfirmation = false
    
    private let searchPadding: CGFloat = 12
    private let searchCornerRadius: CGFloat = 10
    private let searchBG: Color = Color(nsColor: .controlBackgroundColor)
    private let searchBorder: Color = Color(nsColor: .textBackgroundColor)
    private let searchBorderFocused: Color = Color.blue
    
    var filteredDirectories: [String] {
        if searchFilter.isEmpty {
            return appModel.customDirectories
        }
        return appModel.customDirectories.filter {
            $0.localizedCaseInsensitiveContains(searchFilter)
        }
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            VStack(alignment: .leading, spacing: 4) {
                Text("Application Directories")
                    .font(.system(size: 15, weight: .semibold))
                Text("Custom directories to scan for additional applications.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            
            // Built-in directories info
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text("Built-in directories (always scanned):")
                        .font(.system(size: 12, weight: .medium))
                }
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities"], id: \.self) { dir in
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark")
                                .font(.system(size: 9))
                                .foregroundStyle(.green)
                            Text(dir)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(8)
                .background(Color(nsColor: NSColor.separatorColor))
                .cornerRadius(8)
            }
            
            Divider()
            
            // Custom directories section
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 11))
                        .foregroundStyle(.yellow)
                    Text(String(localized: "Custom directories (\(filteredDirectories.count) added)"))
                        .font(.system(size: 12, weight: .medium))
                }
                
                // Search bar
                HStack {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField("Filter directories...", text: $searchFilter)
                        .textFieldStyle(.plain)
                    if !searchFilter.isEmpty {
                        Button(action: { searchFilter = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, LayoutMetrics.searchPadding)
                .padding(.vertical, 10)
                .background(searchBG)
                .cornerRadius(LayoutMetrics.searchCornerRadius)
                .overlay(
                    RoundedRectangle(cornerRadius: LayoutMetrics.searchCornerRadius)
                        .stroke(searchFilter.isEmpty ? searchBorder : searchBorderFocused, lineWidth: 1)
                )
                
                // Directory list
                if filteredDirectories.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "folder.badge.questionmark")
                            .font(.system(size: 28))
                            .foregroundStyle(.quaternary)
                        Text(appModel.customDirectories.isEmpty ? "No custom directories added" : "No directories match your search")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 80)
                } else {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(filteredDirectories, id: \.self) { dir in
                                AppDirectoryRow(
                                    path: dir,
                                    onRemove: {
                                        appModel.removeCustomDirectory(dir)
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                    .frame(maxHeight: 120)
                }
                
                // Add directory area
                HStack(spacing: 8) {
                    Button(action: { showPicker = true }) {
                        HStack(spacing: 6) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 12))
                            Text("Add Directory")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color(nsColor: .controlBackgroundColor))
                        )
                    }
                    .buttonStyle(.plain)
                    .fileImporter(
                        isPresented: $showPicker,
                        allowedContentTypes: [.item],
                        allowsMultipleSelection: false
                    ) { result in
                        switch result {
                        case .success(let urls):
                            if let url = urls.first {
                                let shouldStopAccess = url.startAccessingSecurityScopedResource()
                                defer {
                                    if shouldStopAccess { url.stopAccessingSecurityScopedResource() }
                                }
                                let path = url.path
                                // Verify it's a directory
                                if (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil {
                                    // F-4: capture a security-scoped bookmark while we still have
                                    // access via this picker URL — a plain path string can't be
                                    // turned into one later, and this is what lets access survive
                                    // relaunch if sandboxing is ever enabled.
                                    let bookmarkData = try? url.bookmarkData(
                                        options: .withSecurityScope,
                                        includingResourceValuesForKeys: nil,
                                        relativeTo: nil
                                    )
                                    appModel.addCustomDirectory(path, bookmarkData: bookmarkData)
                                    newDirectoryPath = ""
                                }
                            }
                        case .failure:
                            break
                        }
                    }
                    
                    Spacer()
                    
                    if !appModel.customDirectories.isEmpty {
                        Button(action: {
                            showClearAllConfirmation = true
                        }) {
                            Text("Clear All")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.red)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color.red, lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .confirmationDialog(
                            "Clear All Custom Directories",
                            isPresented: $showClearAllConfirmation,
                            actions: {
                                Button("Clear All", role: .destructive) {
                                    appModel.removeCustomDirectories(appModel.customDirectories)
                                }
                                Button("Cancel", role: .cancel) {}
                            },
                            message: {
                                Text(String(localized: "This will remove all \(appModel.customDirectories.count) custom director\(appModel.customDirectories.count == 1 ? "y" : "ies") and trigger a full app rescan."))
                            }
                        )
                    }
                }
            }
        }
    }
}

// MARK: - App Directory Row

struct AppDirectoryRow: View {
    let path: String
    let onRemove: () -> Void
    @State private var isHovered: Bool = false
    
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .font(.system(size: 14))
                .foregroundStyle(.yellow)
                .frame(width: 24)
            
            Text(path)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .foregroundStyle(.primary)
            
            Spacer()
            
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.blue.opacity(0.1) : Color.clear)
        )
        .onHover { isHovered in
            withAnimation(.easeInOut(duration: 0.1)) {
                self.isHovered = isHovered
            }
        }
    }
}

struct DockSettingsPanel: View {
    @Binding var showInDock: Bool
    
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionContentSpacing) {
            Text("Dock")
                .font(.system(size: 15, weight: .semibold))
            VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacing) {
                HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                    VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                        Text("Show in Dock")
                            .font(.system(size: 14, weight: .medium))
                        Text("Display the MacMuster icon in the Dock when running")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: $showInDock)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .onChange(of: showInDock) { _, newValue in
                            PreferencesStore.shared.saveShowInDock(newValue)
                            NSApp.setActivationPolicy(newValue ? .regular : .accessory)
                        }
                }
                .padding(SettingsLayoutMetrics.sectionContentPadding)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: SettingsLayoutMetrics.sectionContentCornerRadius))
        }
        // `showInDock` starts as a hardcoded `true` in SettingsContentView regardless of what was
        // last saved — without this, the toggle showed "on" even after the user had hidden the
        // Dock icon (and AppDelegate now honors the persisted value at launch, so the two could
        // visibly disagree: dock icon absent, toggle showing enabled).
        .onAppear {
            showInDock = PreferencesStore.shared.loadShowInDock()
        }
    }
}

// MARK: - Backup Settings Panel

struct BackupSettingsPanel: View {
    var body: some View {
        VStack(alignment: .leading, spacing: SettingsLayoutMetrics.sectionContentSpacing) {
            Text("Backup & Restore")
                .font(.system(size: 15, weight: .semibold))
            Text("Save your folders, layout, and settings to a file, or restore them from a previous backup. Restoring also accepts a settings export from Launchie.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 0) {
                backupRow(
                    icon: "square.and.arrow.up",
                    title: "Export Backup",
                    subtitle: "Save folders, layout, and settings to a file"
                ) {
                    StatusBarManager.shared.exportBackup()
                }

                Divider()
                    .padding(.horizontal, SettingsLayoutMetrics.sectionContentPadding)

                backupRow(
                    icon: "square.and.arrow.down",
                    title: "Restore Backup",
                    subtitle: "Restore from a MacMuster backup or a Launchie export"
                ) {
                    StatusBarManager.shared.restoreBackup()
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: SettingsLayoutMetrics.sectionContentCornerRadius))
        }
    }

    private func backupRow(icon: String, title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: SettingsLayoutMetrics.labelSpacingVertical) {
                    Text(title)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(SettingsLayoutMetrics.sectionContentPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}