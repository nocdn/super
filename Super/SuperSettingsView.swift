import AppKit
import SwiftUI

private enum SettingsLayout {
    static let windowWidth: CGFloat = 620
    static let windowHeight: CGFloat = 420
    static let sidebarWidth: CGFloat = 240
    static let detailHorizontalPadding: CGFloat = 24
    static let detailTopPadding: CGFloat = 12
    static let detailBottomPadding: CGFloat = 24
    static let rowSpacing: CGFloat = 16
    static let checkboxScale: CGFloat = 0.94
}

private enum SettingsDestination: String, CaseIterable, Identifiable, Hashable {
    case miniBrowser
    case middleClick
    case stableMouse
    case windowManagement
    case brightScreen
    case noSleepLidClose
    case purePaste
    case folderMonitor
    case general

    static let features = allCases.filter { $0 != .general }

    var id: Self { self }

    var title: String {
        switch self {
        case .miniBrowser: return "Mini Browser"
        case .middleClick: return "Middle Click"
        case .stableMouse: return "Stable Mouse"
        case .windowManagement: return "Window Management"
        case .brightScreen: return "Bright Screen"
        case .noSleepLidClose: return "No Sleep"
        case .purePaste: return "Pure Paste"
        case .folderMonitor: return "Folder Monitor"
        case .general: return "General"
        }
    }

    var systemImage: String {
        switch self {
        case .miniBrowser: return "globe"
        case .middleClick: return "computermouse"
        case .stableMouse: return "cursorarrow.motionlines"
        case .windowManagement: return "macwindow.on.rectangle"
        case .brightScreen: return "sun.max"
        case .noSleepLidClose: return "moon.zzz"
        case .purePaste: return "doc.on.clipboard"
        case .folderMonitor: return "folder"
        case .general: return "gearshape"
        }
    }
}

struct SettingLabel: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct CheckboxSettingRow: View {
    @Binding var isOn: Bool
    let title: String
    let subtitle: String

    var body: some View {
        Toggle(isOn: $isOn) {
            SettingLabel(title: title, subtitle: subtitle)
                .scaleEffect(1 / SettingsLayout.checkboxScale, anchor: .leading)
                .padding(.leading, 4 / SettingsLayout.checkboxScale)
        }
        .toggleStyle(.checkbox)
        .controlSize(.regular)
        .scaleEffect(SettingsLayout.checkboxScale, anchor: .leading)
    }
}

struct SuperSettingsView: View {
    @State private var selectedDestination = SettingsDestination.miniBrowser

    private var listSelection: Binding<SettingsDestination?> {
        Binding(
            get: { selectedDestination },
            set: { destination in
                if let destination {
                    selectedDestination = destination
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(
                    min: SettingsLayout.sidebarWidth,
                    ideal: SettingsLayout.sidebarWidth,
                    max: SettingsLayout.sidebarWidth
                )
                .toolbar(removing: .sidebarToggle)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        Button {
                            // Decorative control matching the reference settings shell.
                        } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                    }
                }
        } detail: {
            detail
        }
        .frame(width: SettingsLayout.windowWidth, height: SettingsLayout.windowHeight)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(SettingsDestination.features, selection: listSelection) { destination in
                sidebarLabel(for: destination)
                    .tag(destination)
            }
            .listStyle(.sidebar)
            .environment(\.font, .body.weight(.regular))

            List(selection: listSelection) {
                sidebarLabel(for: .general)
                    .tag(SettingsDestination.general)
            }
            .listStyle(.sidebar)
            .environment(\.font, .body.weight(.regular))
            .scrollDisabled(true)
            .frame(height: 40)
        }
    }

    private func sidebarLabel(for destination: SettingsDestination) -> some View {
        Label {
            Text(destination.title)
                .fontWeight(.regular)
        } icon: {
            Image(systemName: destination.systemImage)
        }
    }

    @ViewBuilder
    private var detail: some View {
        switch selectedDestination {
        case .miniBrowser:
            MiniBrowserSettingsView()
        case .middleClick:
            MiddleClickSettingsView()
        case .stableMouse:
            StableMouseSettingsView()
        case .windowManagement:
            WindowManagementSettingsView()
        case .brightScreen:
            BrightScreenSettingsView()
        case .noSleepLidClose:
            NoSleepSettingsView()
        case .purePaste:
            PurePasteSettingsView()
        case .folderMonitor:
            FolderMonitorSettingsView()
        case .general:
            GeneralSettingsView()
        }
    }
}

private struct SettingsPage<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsLayout.rowSpacing) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, SettingsLayout.detailTopPadding)
            .padding(.horizontal, SettingsLayout.detailHorizontalPadding)
            .padding(.bottom, SettingsLayout.detailBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct MiniBrowserSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.miniBrowserEnabled },
                    set: { appState.setMiniBrowserEnabled($0) }
                ),
                title: "Show mini browser",
                subtitle: "Shows or hides the browser for this session."
            )
            .disabled(!appState.featurePermissionsGranted)

            KeyboardShortcutSettingRow(action: .toggleMiniBrowser)
        }
    }
}

private struct MiddleClickSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.middleClickEnabled },
                    set: { appState.setMiddleClickEnabled($0) }
                ),
                title: "Enable middle click",
                subtitle: "Converts a quick three-finger trackpad tap into a middle click."
            )
            .disabled(!appState.featurePermissionsGranted)
        }
    }
}

private struct StableMouseSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.stableMouseEnabled },
                    set: { appState.setStableMouseEnabled($0) }
                ),
                title: "Enable stable mouse",
                subtitle: "Uses linear tracking and consistent scrolling for external mice."
            )
            .disabled(!appState.featurePermissionsGranted)
        }
    }
}

private struct WindowManagementSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.windowManagementEnabled },
                    set: { appState.setWindowManagementEnabled($0) }
                ),
                title: "Enable window management",
                subtitle: "Enables Super's built-in shortcuts for arranging windows."
            )
            .disabled(!appState.featurePermissionsGranted)
        }
    }
}

private struct BrightScreenSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.brightScreenEnabled },
                    set: { appState.setBrightScreenEnabled($0) }
                ),
                title: "Enable Bright Screen",
                subtitle: "Increases the brightness of supported built-in displays."
            )

            ReminderDelaySettingRow(
                title: "Reminder",
                subtitle: "Reminds you after boosted brightness has stayed enabled.",
                selection: $settings.brightScreenReminderDelay
            )

            KeyboardShortcutSettingRow(action: .toggleBrightScreen)
        }
    }
}

private struct NoSleepSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.noSleepLidCloseEnabled },
                    set: { appState.setNoSleepLidCloseEnabled($0) }
                ),
                title: "Prevent sleep when the lid closes",
                subtitle: "Requires administrator approval when the setting changes."
            )
            .disabled(appState.noSleepLidCloseIsBusy)

            ReminderDelaySettingRow(
                title: "Reminder",
                subtitle: "Reminds you after lid-close sleep has stayed disabled.",
                selection: $settings.noSleepLidCloseReminderDelay
            )

            KeyboardShortcutSettingRow(action: .toggleNoSleepLidClose)
        }
    }
}

private struct PurePasteSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.purePasteEnabled },
                    set: { appState.setPurePasteEnabled($0) }
                ),
                title: "Enable Pure Paste",
                subtitle: "Pastes the clipboard as plain text with the configured shortcut."
            )
            .disabled(!appState.featurePermissionsGranted)

            CheckboxSettingRow(
                isOn: $settings.purePasteStripNewlines,
                title: "Strip leading and trailing newlines",
                subtitle: "Removes newline characters from the start and end of the pasted text."
            )
            .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)

            CheckboxSettingRow(
                isOn: $settings.purePasteStripSpaces,
                title: "Strip leading and trailing spaces",
                subtitle: "Removes space characters from the start and end of the pasted text."
            )
            .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)

            KeyboardShortcutSettingRow(action: .pastePlainText)
                .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)
        }
    }
}

private struct FolderMonitorSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.monitorCopyFolderEnabled },
                    set: { appState.setMonitorCopyFolderEnabled($0) }
                ),
                title: "Monitor folder",
                subtitle: "Copies new files to the clipboard, then moves them to the Trash."
            )
            .disabled(!appState.featurePermissionsGranted || !appState.hasMonitorCopyFolder)

            HStack(spacing: 8) {
                SettingLabel(
                    title: "Folder to watch",
                    subtitle: appState.monitorCopyFolderPath ?? "No folder selected."
                )
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 280, alignment: .leading)

                Spacer()

                if appState.hasMonitorCopyFolder {
                    Button("Clear") {
                        appState.clearMonitorCopyFolder()
                    }
                }

                Button(appState.hasMonitorCopyFolder ? "Change…" : "Choose…") {
                    appState.chooseMonitorCopyFolder()
                }
                .disabled(!appState.featurePermissionsGranted)
            }
        }
    }
}

private struct GeneralSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            CheckboxSettingRow(
                isOn: Binding(
                    get: { appState.startsAtLogin },
                    set: { appState.setStartsAtLogin($0) }
                ),
                title: "Start at login",
                subtitle: "Starts Super automatically after you sign in."
            )

            HStack {
                SettingLabel(
                    title: "Feature permissions",
                    subtitle: "Required for shortcuts, input events, and window controls."
                )
                Spacer()
                Text(appState.featurePermissionStatusText)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ReminderDelaySettingRow: View {
    let title: String
    let subtitle: String
    @Binding var selection: ReminderDelay

    var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            Picker(title, selection: $selection) {
                ForEach(ReminderDelay.allCases) { delay in
                    Text(delay.displayName).tag(delay)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 140, alignment: .trailing)
        }
    }
}
