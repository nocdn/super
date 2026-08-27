import AppKit
import SharedUI
import Combine
import SwiftUI

private enum SettingsLayout {
    static let windowWidth: CGFloat = 720
    static let windowHeight: CGFloat = 500
    static let sidebarWidth: CGFloat = 240
    static let detailHorizontalPadding: CGFloat = 24
    static let detailTopPadding: CGFloat = 12
    static let detailBottomPadding: CGFloat = 24
    static let rowSpacing: CGFloat = 16
}

enum SettingsDestination: String, CaseIterable, Identifiable, Hashable {
    case miniBrowser
    case quickChat
    case middleClick
    case stableMouse
    case windowManagement
    case brightScreen
    case noSleepLidClose
    case maxFanSpeed
    case clipboardJS
    case purePaste
    case folderMonitor
    case contextMenu
    case general

    static let features = allCases.filter { $0 != .general }

    var id: Self { self }

    var title: String {
        switch self {
        case .miniBrowser: return "Mini Browser"
        case .quickChat: return "Quick Chat"
        case .middleClick: return "Middle Click"
        case .stableMouse: return "Stable Mouse"
        case .windowManagement: return "Window Management"
        case .brightScreen: return "Extra brightness"
        case .noSleepLidClose: return "No Sleep"
        case .maxFanSpeed: return "Max Fan Speed"
        case .clipboardJS: return "Clipboard JS"
        case .purePaste: return "Pure Paste"
        case .folderMonitor: return "Folder Monitor"
        case .contextMenu: return "Context Menu"
        case .general: return "General"
        }
    }
}

@MainActor
final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()

    @Published var selectedDestination = SettingsDestination.miniBrowser
    @Published private(set) var openRequestID = UUID()

    func open(_ destination: SettingsDestination? = nil) {
        if let destination {
            selectedDestination = destination
        }
        openRequestID = UUID()
    }
}

struct SuperSettingsView: View {
    @ObservedObject private var navigation = SettingsNavigation.shared

    private var listSelection: Binding<SettingsDestination?> {
        Binding(
            get: { navigation.selectedDestination },
            set: { destination in
                if let destination {
                    navigation.selectedDestination = destination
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
                            navigation.selectedDestination = .general
                        } label: {
                            Label("General", systemImage: "gearshape")
                        }
                        .help("Open General settings")
                    }
                }
        } detail: {
            detail
        }
        .frame(width: SettingsLayout.windowWidth, height: SettingsLayout.windowHeight)
        .onAppear {
            SettingsFocus.resignAfterCommit()
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            List(SettingsDestination.features, selection: listSelection) { destination in
                sidebarLabel(for: destination)
                    .tag(destination)
            }
            .listStyle(.sidebar)
            .environment(\.font, .body.weight(.regular))
            .contentMargins(.top, 8, for: .scrollContent)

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
        Text(destination.title)
            .fontWeight(.regular)
    }

    @ViewBuilder
    private var detail: some View {
        switch navigation.selectedDestination {
        case .miniBrowser:
            MiniBrowserSettingsView()
        case .quickChat:
            QuickChatSettingsView()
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
        case .maxFanSpeed:
            MaxFanSpeedSettingsView()
        case .clipboardJS:
            ClipboardJSSettingsView()
        case .purePaste:
            PurePasteSettingsView()
        case .folderMonitor:
            FolderMonitorSettingsView()
        case .contextMenu:
            ContextMenuSettingsView()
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
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.miniBrowserEnabled },
                    set: { appState.setMiniBrowserEnabled($0) }
                ),
                title: "Show mini browser",
                subtitle: "Shows or hides the browser for this session."
            )
            .disabled(!appState.featurePermissionsGranted)

            SuperKeyboardShortcutSettingRow(action: .toggleMiniBrowser)
        }
    }
}

private struct QuickChatSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var preferences = QuickChatPreferences.shared

    private var apiKeyBinding: Binding<String> {
        Binding(
            get: { preferences.apiKey(for: preferences.provider) },
            set: { preferences.setAPIKey($0, for: preferences.provider) }
        )
    }

    private var modelBinding: Binding<String> {
        Binding(
            get: { preferences.currentModelID },
            set: { preferences.setModelID($0, for: preferences.provider) }
        )
    }

    private var reasoningEffortBinding: Binding<QuickChatReasoningEffort> {
        Binding(
            get: { preferences.currentDefaultReasoningEffort },
            set: { preferences.setReasoningEffort($0, for: preferences.provider) }
        )
    }

    private var searchAPIKeyBinding: Binding<String> {
        Binding(
            get: { preferences.searchAPIKey(for: preferences.searchProvider) },
            set: { preferences.setSearchAPIKey($0, for: preferences.searchProvider) }
        )
    }

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.quickChatEnabled },
                    set: { appState.setQuickChatEnabled($0) }
                ),
                title: "Enable Quick Chat",
                subtitle: "Shows or hides the chat with left Command + right Command."
            )
            .disabled(!appState.featurePermissionsGranted)

            HStack {
                SettingLabel(
                    title: "New chat timeout",
                    subtitle: "Starts a new chat when reopening after this many seconds."
                )
                Spacer()
                TextField(
                    "Seconds",
                    value: $preferences.newChatTimeoutSeconds,
                    format: .number
                )
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 100)
                .settingsResignsFocusOnCommit()
                .accessibilityLabel("New chat timeout in seconds")
            }

            SwitchSettingRow(
                isOn: $preferences.alwaysCollapsesAgentWork,
                title: "Always collapse model work",
                subtitle: "Starts reasoning and tool activity collapsed. You can still expand it."
            )

            SwitchSettingRow(
                isOn: $preferences.automaticallyCollapsesAgentWork,
                title: "Automatically collapse model work",
                subtitle: "Collapses reasoning and tool activity when a response finishes."
            )
            .disabled(preferences.alwaysCollapsesAgentWork)

            HStack {
                SettingLabel(
                    title: "Provider",
                    subtitle: "The LLM provider used for new messages."
                )
                Spacer()
                Picker("Provider", selection: $preferences.provider) {
                    ForEach(QuickChatProvider.allCases) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 160, alignment: .trailing)
            }

            if preferences.provider == .openCode {
                HStack {
                    SettingLabel(
                        title: "Authenticated OpenCode models",
                        subtitle: preferences.openCodeStatusText
                    )
                    Spacer()
                    if preferences.isLoadingOpenCodeModels {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button("Refresh") {
                        preferences.refreshOpenCodeModels(restartServer: true)
                    }
                    .disabled(preferences.isLoadingOpenCodeModels)
                }
            } else {
                HStack {
                    SettingLabel(
                        title: preferences.provider.apiKeyTitle,
                        subtitle: "Saved automatically in Keychain."
                    )
                    Spacer()
                    SecureField("API key", text: apiKeyBinding)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .onSubmit {
                            preferences.refreshModels(for: preferences.provider)
                        }
                        .settingsResignsFocusOnCommit()
                        .accessibilityLabel(preferences.provider.apiKeyTitle)
                }

                HStack {
                    SettingLabel(
                        title: "Available \(preferences.provider.displayName) models",
                        subtitle: preferences.modelStatusText(for: preferences.provider)
                    )
                    Spacer()
                    if preferences.isLoadingModels(for: preferences.provider) {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Button("Refresh") {
                        preferences.refreshModels(for: preferences.provider)
                    }
                    .disabled(!preferences.canRefreshModels(for: preferences.provider))
                }
            }

            HStack {
                SettingLabel(
                    title: "Model",
                    subtitle: "The model used by this provider."
                )
                Spacer()
                if preferences.provider == .openCode,
                   preferences.modelsForCurrentProvider.isEmpty {
                    Text(preferences.isLoadingOpenCodeModels ? "Loading..." : "Unavailable")
                        .foregroundStyle(.secondary)
                        .frame(width: 220, alignment: .trailing)
                } else {
                    Picker("Model", selection: modelBinding) {
                        ForEach(preferences.modelsForCurrentProvider) { model in
                            Text(model.displayName).tag(model.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(
                        width: 220,
                        alignment: .trailing
                    )
                }
            }

            if preferences.modelsForCurrentProvider.contains(where: {
                $0.id == preferences.currentModelID
            }) {
                HStack {
                    SettingLabel(
                        title: "Default reasoning effort",
                        subtitle: "Initial effort for new chats with this model."
                    )
                    Spacer()
                    Picker("Default reasoning effort", selection: reasoningEffortBinding) {
                        ForEach(preferences.currentSupportedReasoningEfforts) { effort in
                            Text(effort.title).tag(effort)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 160, alignment: .trailing)
                }
            }

            PromptTemplateSetting(
                text: $preferences.systemPrompt,
                title: "System prompt",
                subtitle: "Instructions sent to the model before each conversation."
            )

            SwitchSettingRow(
                isOn: $preferences.isSearchToolEnabled,
                title: "Search tool",
                subtitle: "Makes web search available with Command-Return in Quick Chat."
            )

            if preferences.isSearchToolEnabled {
                HStack {
                    SettingLabel(
                        title: "Search provider",
                        subtitle: "The service used for web searches and page reading."
                    )
                    Spacer()
                    Picker("Search provider", selection: $preferences.searchProvider) {
                        ForEach(QuickChatSearchProvider.allCases) { provider in
                            Text(provider.displayName).tag(provider)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 160, alignment: .trailing)
                }

                HStack {
                    SettingLabel(
                        title: preferences.searchProvider.apiKeyTitle,
                        subtitle: "Saved automatically in Keychain."
                    )
                    Spacer()
                    SecureField("API key", text: searchAPIKeyBinding)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .settingsResignsFocusOnCommit()
                        .accessibilityLabel(preferences.searchProvider.apiKeyTitle)
                }

                if preferences.searchProvider == .parallel {
                    HStack {
                        SettingLabel(
                            title: "Parallel mode",
                            subtitle: preferences.parallelSearchMode.description
                        )
                        Spacer()
                        Picker("Parallel mode", selection: $preferences.parallelSearchMode) {
                            ForEach(QuickChatParallelSearchMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 160, alignment: .trailing)
                    }
                }

                PromptTemplateSetting(
                    text: $preferences.searchToolPrompt,
                    title: "Search tool prompt",
                    subtitle: "Appended to main system prompt, explaining use of search tool."
                )
            }
        }
    }
}

private struct PromptTemplateSetting: View {
    @Binding var text: String
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingLabel(title: title, subtitle: subtitle)
                Spacer()
                PlaceholderHelpButton(
                    items: Self.helpItems,
                    footer: "Placeholders resolve when a message is sent. Clipboard and selected text are limited to 20,000 characters.",
                    tokenWidth: 154,
                    accessibilityLabel: "Show available prompt placeholders"
                )
            }

            SettingsPlaceholderTextEditor(
                text: $text,
                accessibilityLabel: title,
                style: .knownTokens(QuickChatPromptTemplate.supportedPlaceholders)
            )
            .settingsTextArea(accessibilityLabel: title)
        }
    }

    private static let helpItems = [
        PlaceholderHelpItem(token: "{dateTime}", description: "The current local date and time"),
        PlaceholderHelpItem(token: "{date-{ ... }}", description: "Custom date; supports DD, MM, YY, YYYY, hh, mm, and ss with - _ . or : separators"),
        PlaceholderHelpItem(token: "{date}", description: "The current local date"),
        PlaceholderHelpItem(token: "{time}", description: "The current local time"),
        PlaceholderHelpItem(token: "{weekday}", description: "The current weekday"),
        PlaceholderHelpItem(token: "{timeZone}", description: "The current time zone identifier"),
        PlaceholderHelpItem(token: "{locale}", description: "The current locale identifier"),
        PlaceholderHelpItem(token: "{provider}", description: "The selected LLM provider"),
        PlaceholderHelpItem(token: "{model}", description: "The selected model"),
        PlaceholderHelpItem(token: "{reasoningEffort}", description: "The selected reasoning effort"),
        PlaceholderHelpItem(token: "{searchProvider}", description: "The search provider, or Disabled"),
        PlaceholderHelpItem(token: "{app}", description: "The application focused before Quick Chat opened"),
        PlaceholderHelpItem(token: "{window}", description: "That application's focused window title"),
        PlaceholderHelpItem(token: "{selectedText}", description: "Text selected before Quick Chat opened"),
        PlaceholderHelpItem(token: "{clipboard}", description: "Current plain-text clipboard contents"),
        PlaceholderHelpItem(token: "{attachmentCount}", description: "Number of attachments in the current message"),
        PlaceholderHelpItem(token: "{attachmentNames}", description: "Attachment file names in the current message"),
        PlaceholderHelpItem(token: "{chatStartedAt}", description: "The date and time this conversation started"),
        PlaceholderHelpItem(token: "{userName}", description: "The current macOS user's name"),
        PlaceholderHelpItem(token: "{computerName}", description: "This Mac's network name"),
    ]
}

private struct MiddleClickSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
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
            SwitchSettingRow(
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
            SwitchSettingRow(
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
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.brightScreenEnabled },
                    set: { appState.setBrightScreenEnabled($0) }
                ),
                title: "Enable Extra brightness",
                subtitle: "Increases the brightness of supported built-in displays."
            )

            ReminderDelaySettingRow(
                title: "Reminder",
                subtitle: "Reminds you after boosted brightness has stayed enabled.",
                selection: $settings.brightScreenReminderDelay
            )

            SuperKeyboardShortcutSettingRow(action: .toggleBrightScreen)
        }
    }
}

private struct NoSleepSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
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

            SuperKeyboardShortcutSettingRow(action: .toggleNoSleepLidClose)
        }
    }
}

private struct MaxFanSpeedSettingsView: View {
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            ReminderDelaySettingRow(
                title: "Reminder",
                subtitle: "Reminds you after max fan speed has stayed enabled.",
                selection: $settings.maxFanSpeedReminderDelay
            )

            SuperKeyboardShortcutSettingRow(action: .toggleMaxFanSpeed)
        }
    }
}

private struct ClipboardJSSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared
    @State private var testInput = ""
    @State private var testOutput = ""
    @State private var isRunningTest = false

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.clipboardJSEnabled },
                    set: { appState.setClipboardJSEnabled($0) }
                ),
                title: "Enable Clipboard JS",
                subtitle: "Transforms newly copied plain text with your JavaScript."
            )

            VStack(alignment: .leading, spacing: 6) {
                SettingLabel(
                    title: "JavaScript",
                    subtitle: "Use `input` or `$.text`, then return a value or end with an expression."
                )

                TextEditor(text: $settings.clipboardJSScript)
                    .font(.system(.body, design: .monospaced))
                    .settingsTextArea(accessibilityLabel: "Clipboard JavaScript")
                    .settingsResignsFocusOnCommit()
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Input")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField("", text: $testInput, axis: .vertical)
                        .lineLimit(3...5)
                        .settingsResignsFocusOnCommit()
                        .accessibilityLabel("Input")
                }
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Output")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField("", text: $testOutput, axis: .vertical)
                        .lineLimit(3...5)
                        .disabled(true)
                        .accessibilityLabel("Output")
                }
                .frame(maxWidth: .infinity)
            }

            HStack {
                SettingLabel(
                    title: "Run test",
                    subtitle: "Runs the JavaScript with Input and shows the result in Output."
                )

                Spacer()

                Button(isRunningTest ? "Running…" : "Run") {
                    runTest()
                }
                .disabled(isRunningTest)
            }
        }
    }

    private func runTest() {
        isRunningTest = true
        appState.runClipboardJSTest(
            script: settings.clipboardJSScript,
            input: testInput
        ) { result in
            isRunningTest = false
            switch result {
            case .success(let output):
                testOutput = output
            case .failure(let error):
                testOutput = "Error: \(error.localizedDescription)"
            }
        }
    }
}

private struct PurePasteSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.purePasteEnabled },
                    set: { appState.setPurePasteEnabled($0) }
                ),
                title: "Enable Pure Paste",
                subtitle: settings.purePasteAutomaticallyPurify
                    ? "Cleans newly copied text (never files or images) so a normal paste is already plain."
                    : "Pastes copied text as plain text with the configured shortcut. File and image copies are ignored."
            )
            .disabled(!appState.featurePermissionsGranted)

            SwitchSettingRow(
                isOn: $settings.purePasteStripNewlines,
                title: "Strip leading and trailing newlines",
                subtitle: "Removes newline characters from the start and end of the text."
            )
            .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)

            SwitchSettingRow(
                isOn: $settings.purePasteStripSpaces,
                title: "Strip leading and trailing spaces",
                subtitle: "Removes space characters from the start and end of the text."
            )
            .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)

            SwitchSettingRow(
                isOn: $settings.purePasteAutomaticallyPurify,
                title: "Automatically paste purified text",
                subtitle: "On copy of text (including rich text), replaces the clipboard with plain text. Skips file and image copies."
            )
            .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)

            SwitchSettingRow(
                isOn: $settings.purePasteConvertHEICImages,
                title: "Convert HEIC images",
                subtitle: "On copy of a HEIC image, replaces the clipboard with a high-quality JPEG of the same photo."
            )
            .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)

            if !settings.purePasteAutomaticallyPurify {
                SuperKeyboardShortcutSettingRow(action: .pastePlainText)
                    .disabled(!appState.featurePermissionsGranted || !appState.purePasteEnabled)
            }
        }
    }
}

private struct FolderMonitorSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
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

private struct ContextMenuSettingsView: View {
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            SettingLabel(
                title: "Finder context menu",
                subtitle: "Adds actions to the right-click menu for files. Uses Super’s Finder Sync extension; enable it under System Settings → Login Items & Extensions → Finder Extensions if items do not appear."
            )

            SwitchSettingRow(
                isOn: $settings.contextMenuAirDropEnabled,
                title: "AirDrop",
                subtitle: "Shows an AirDrop action that opens the AirDrop share sheet for the selected file(s)."
            )

            SwitchSettingRow(
                isOn: $settings.contextMenuDimensionsEnabled,
                title: "Dimensions",
                subtitle: "Shows image or video pixel size (for example 2455 × 681). Choosing it copies the size to the clipboard."
            )
        }
    }
}

private struct GeneralSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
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

            HStack {
                SettingLabel(
                    title: "Privileged helper",
                    subtitle: appState.privilegedHelperStatusText == "Waiting for approval"
                        ? "Allow Super Privileged Helper in the system notification or in Login Items & Extensions. Super checks every second until it is on."
                        : "One administrator approval covers fan speed, lid-close sleep, and future Super root work."
                )
                Spacer()
                Text(appState.privilegedHelperStatusText)
                    .foregroundStyle(.secondary)
                if let actionTitle = appState.privilegedHelperActionTitle {
                    Button(actionTitle) {
                        appState.installPrivilegedHelper()
                    }
                }
            }
            .onAppear {
                appState.refreshPrivilegedHelperStatus()
            }
        }
    }
}

private struct ReminderDelaySettingRow: View {
    let title: String
    let subtitle: String
    @Binding var selection: ReminderDelay

    var body: some View {
        SettingsMenuRow(
            title: title,
            subtitle: subtitle,
            selection: $selection,
            menuWidth: 140
        ) {
            ForEach(ReminderDelay.allCases) { delay in
                Text(delay.displayName).tag(delay)
            }
        }
    }
}
