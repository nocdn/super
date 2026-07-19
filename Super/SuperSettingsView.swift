import AppKit
import SwiftUI

private enum SettingsLayout {
    static let windowWidth: CGFloat = 740
    static let windowHeight: CGFloat = 420
    static let sidebarMinimumWidth: CGFloat = 180
    static let sidebarIdealWidth: CGFloat = 200
    static let sidebarMaximumWidth: CGFloat = 260
    static let detailPadding: CGFloat = 24
    static let checkboxScale: CGFloat = 0.94
}

private enum SidebarFocus {
    case features
    case general
}

private enum SettingsDestination: String, CaseIterable, Identifiable {
    case miniBrowser
    case middleClick
    case stableMouse
    case windowManagement
    case brightScreen
    case noSleepLidClose
    case folderMonitor
    case general

    static let features = allCases.filter { $0 != .general }

    var id: Self { self }

    var title: String {
        switch self {
        case .miniBrowser: return "Mini browser"
        case .middleClick: return "Middle click"
        case .stableMouse: return "Stable mouse"
        case .windowManagement: return "Window management"
        case .brightScreen: return "Bright Screen"
        case .noSleepLidClose: return "No sleep"
        case .folderMonitor: return "Folder monitor"
        case .general: return "General"
        }
    }

    var systemImage: String {
        switch self {
        case .miniBrowser: return "globe"
        case .middleClick: return "hand.tap"
        case .stableMouse: return "computermouse"
        case .windowManagement: return "macwindow.on.rectangle"
        case .brightScreen: return "sun.max"
        case .noSleepLidClose: return "moon.zzz"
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
    @FocusState private var sidebarFocus: SidebarFocus?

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
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar
                .navigationSplitViewColumnWidth(
                    min: SettingsLayout.sidebarMinimumWidth,
                    ideal: SettingsLayout.sidebarIdealWidth,
                    max: SettingsLayout.sidebarMaximumWidth
                )
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
        }
        .navigationSplitViewStyle(.balanced)
        .frame(
            minWidth: SettingsLayout.windowWidth,
            idealWidth: SettingsLayout.windowWidth,
            minHeight: SettingsLayout.windowHeight,
            idealHeight: SettingsLayout.windowHeight
        )
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(SettingsDestination.features, selection: listSelection) { destination in
                Label(destination.title, systemImage: destination.systemImage)
                    .tag(destination)
            }
            .listStyle(.sidebar)
            .focused($sidebarFocus, equals: .features)
            .onMoveCommand { direction in
                guard direction == .down, selectedDestination == .folderMonitor else { return }
                selectedDestination = .general
                sidebarFocus = .general
            }

            Divider()

            List(selection: listSelection) {
                Label(
                    SettingsDestination.general.title,
                    systemImage: SettingsDestination.general.systemImage
                )
                .tag(SettingsDestination.general)
            }
            .listStyle(.sidebar)
            .scrollDisabled(true)
            .focused($sidebarFocus, equals: .general)
            .onMoveCommand { direction in
                guard direction == .up else { return }
                selectedDestination = .folderMonitor
                sidebarFocus = .features
            }
            .frame(height: 48)
        }
        .background {
            NonCollapsibleSidebarConfiguration(
                minimumWidth: SettingsLayout.sidebarMinimumWidth,
                maximumWidth: SettingsLayout.sidebarMaximumWidth
            )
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
        case .folderMonitor:
            FolderMonitorSettingsView()
        case .general:
            GeneralSettingsView()
        }
    }
}

private struct NonCollapsibleSidebarConfiguration: NSViewRepresentable {
    let minimumWidth: CGFloat
    let maximumWidth: CGFloat

    func makeNSView(context: Context) -> NonCollapsibleSidebarConfigurationView {
        NonCollapsibleSidebarConfigurationView(
            minimumWidth: minimumWidth,
            maximumWidth: maximumWidth
        )
    }

    func updateNSView(
        _ view: NonCollapsibleSidebarConfigurationView,
        context: Context
    ) {
        view.minimumWidth = minimumWidth
        view.maximumWidth = maximumWidth
        view.configure()
    }
}

private final class NonCollapsibleSidebarConfigurationView: NSView {
    var minimumWidth: CGFloat
    var maximumWidth: CGFloat

    private var didLogConfiguration = false
    private var didLogFailure = false

    init(minimumWidth: CGFloat, maximumWidth: CGFloat) {
        self.minimumWidth = minimumWidth
        self.maximumWidth = maximumWidth
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configure()
    }

    func configure(attempt: Int = 0) {
        guard window != nil else { return }

        if let sidebarItem = enclosingSplitViewController()?.splitViewItems.first {
            sidebarItem.canCollapse = false
            sidebarItem.minimumThickness = minimumWidth
            sidebarItem.maximumThickness = maximumWidth

            if !didLogConfiguration {
                didLogConfiguration = true
                SuperLog.info("settings sidebar configured as non-collapsible")
            }
            return
        }

        guard attempt < 10 else {
            if !didLogFailure {
                didLogFailure = true
                SuperLog.warning("could not configure settings sidebar collapse behavior")
            }
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.configure(attempt: attempt + 1)
        }
    }

    private func enclosingSplitViewController() -> NSSplitViewController? {
        var responder: NSResponder? = self

        while let currentResponder = responder {
            if let splitViewController = currentResponder as? NSSplitViewController {
                return splitViewController
            }

            if let viewController = currentResponder as? NSViewController {
                var parent = viewController.parent
                while let currentParent = parent {
                    if let splitViewController = currentParent as? NSSplitViewController {
                        return splitViewController
                    }
                    parent = currentParent.parent
                }
            }

            responder = currentResponder.nextResponder
        }

        return nil
    }
}

private struct SettingsPage<Content: View>: View {
    let title: String
    let subtitle: String
    let content: Content

    init(
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                }

                Divider()
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(SettingsLayout.detailPadding)
        }
    }
}

private struct MiniBrowserSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage(
            title: "Mini browser",
            subtitle: "Keep a floating browser above your other windows."
        ) {
            VStack(alignment: .leading, spacing: 16) {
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
}

private struct MiddleClickSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage(
            title: "Middle click",
            subtitle: "Use a trackpad gesture as a middle mouse click."
        ) {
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
        SettingsPage(
            title: "Stable mouse",
            subtitle: "Make external mouse movement and scrolling more consistent."
        ) {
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
        SettingsPage(
            title: "Window management",
            subtitle: "Move and resize windows with Option-key shortcuts."
        ) {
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
        SettingsPage(
            title: "Bright Screen",
            subtitle: "Boost the built-in XDR display for non-HDR content."
        ) {
            VStack(alignment: .leading, spacing: 16) {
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
}

private struct NoSleepSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage(
            title: "No sleep on lid close",
            subtitle: "Keep your Mac awake while its lid is closed."
        ) {
            VStack(alignment: .leading, spacing: 16) {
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
}

private struct FolderMonitorSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage(
            title: "Folder monitor",
            subtitle: "Automatically copy newly added files to the clipboard."
        ) {
            VStack(alignment: .leading, spacing: 16) {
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
}

private struct GeneralSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage(
            title: "General",
            subtitle: "Configure how Super starts and accesses the system."
        ) {
            VStack(alignment: .leading, spacing: 16) {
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
