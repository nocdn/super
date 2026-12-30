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
    case dictate
    case appWheel
    case middleClick
    case trackpadCorners
    case stableMouse
    case windowManagement
    case brightScreen
    case noSleepLidClose
    case maxFanSpeed
    case clipboardJS
    case purePaste
    case agentQuotaUsage
    case preventAppleMusic
    case folderMonitor
    case contextMenu
    case general

    static let features = allCases.filter { $0 != .general }

    var id: Self { self }

    var title: String {
        switch self {
        case .miniBrowser: return "Mini Browser"
        case .quickChat: return "Quick Chat"
        case .dictate: return "Dictate"
        case .appWheel: return "App Wheel"
        case .middleClick: return "Middle Click"
        case .trackpadCorners: return "Trackpad Corners"
        case .stableMouse: return "Stable Mouse"
        case .windowManagement: return "Window Management"
        case .brightScreen: return "Extra brightness"
        case .noSleepLidClose: return "No Sleep"
        case .maxFanSpeed: return "Max Fan Speed"
        case .clipboardJS: return "Clipboard JS"
        case .purePaste: return "Pure Paste"
        case .agentQuotaUsage: return "Agent Quota Usage"
        case .preventAppleMusic: return "Prevent Apple Music"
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
        .settingsAvoidsInitialTextFieldFocus()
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
        case .dictate:
            DictateSettingsView()
        case .appWheel:
            AppWheelSettingsView()
        case .middleClick:
            MiddleClickSettingsView()
        case .trackpadCorners:
            TrackpadCornersSettingsView()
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
        case .agentQuotaUsage:
            AgentQuotaUsageSettingsView()
        case .preventAppleMusic:
            PreventAppleMusicSettingsView()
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

private struct SettingsAPIKeyRow: View {
    let title: String
    let subtitle: String
    @Binding var apiKey: String
    let onSubmit: () -> Void

    init(
        title: String,
        subtitle: String = "Saved automatically in Keychain.",
        apiKey: Binding<String>,
        onSubmit: @escaping () -> Void = {}
    ) {
        self.title = title
        self.subtitle = subtitle
        _apiKey = apiKey
        self.onSubmit = onSubmit
    }

    var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            SecureField("API key", text: $apiKey)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .onSubmit(onSubmit)
                .settingsResignsFocusOnCommit()
                .accessibilityLabel(title)
        }
    }
}

private struct SettingsTextFieldRow: View {
    let title: String
    let subtitle: String
    let placeholder: String
    @Binding var text: String

    var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .settingsResignsFocusOnCommit()
                .accessibilityLabel(title)
        }
    }
}

private struct SettingsModelAvailabilityRow: View {
    let title: String
    let subtitle: String
    let isLoading: Bool
    let isRefreshDisabled: Bool
    let onRefresh: (() -> Void)?

    init(
        title: String,
        subtitle: String,
        isLoading: Bool,
        isRefreshDisabled: Bool = false,
        onRefresh: (() -> Void)? = nil
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isLoading = isLoading
        self.isRefreshDisabled = isRefreshDisabled
        self.onRefresh = onRefresh
    }

    var body: some View {
        HStack {
            SettingLabel(title: title, subtitle: subtitle)
            Spacer()
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading available models")
            }
            if let onRefresh {
                Button("Refresh", action: onRefresh)
                    .disabled(isRefreshDisabled)
            }
        }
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

            SettingsMenuRow(
                title: "Window width",
                subtitle: "Width of the Quick Chat window.",
                selection: $preferences.windowWidth,
                items: QuickChatWindowDimension.allCases.map { (id: $0, title: $0.title) }
            )

            SettingsMenuRow(
                title: "Window height",
                subtitle: "Height of the Quick Chat window.",
                selection: $preferences.windowHeight,
                items: QuickChatWindowDimension.allCases.map { (id: $0, title: $0.title) }
            )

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

            SettingsMenuRow(
                title: "Provider",
                subtitle: "The LLM provider used for new messages.",
                selection: $preferences.provider,
                menuWidth: 160,
                items: QuickChatProvider.allCases.map { (id: $0, title: $0.displayName) }
            )

            if preferences.provider == .openCode {
                SettingsModelAvailabilityRow(
                    title: "Authenticated OpenCode models",
                    subtitle: preferences.openCodeStatusText,
                    isLoading: preferences.isLoadingOpenCodeModels,
                    isRefreshDisabled: preferences.isLoadingOpenCodeModels,
                    onRefresh: {
                        preferences.refreshOpenCodeModels(restartServer: true)
                    }
                )
            } else {
                SettingsAPIKeyRow(
                    title: preferences.provider.apiKeyTitle,
                    apiKey: apiKeyBinding,
                    onSubmit: {
                        preferences.refreshModels(for: preferences.provider)
                    }
                )

                SettingsModelAvailabilityRow(
                    title: "Available \(preferences.provider.displayName) models",
                    subtitle: preferences.modelStatusText(for: preferences.provider),
                    isLoading: preferences.isLoadingModels(for: preferences.provider),
                    isRefreshDisabled: !preferences.canRefreshModels(
                        for: preferences.provider
                    ),
                    onRefresh: {
                        preferences.refreshModels(for: preferences.provider)
                    }
                )
            }

            if preferences.provider == .openCode,
               preferences.modelsForCurrentProvider.isEmpty {
                HStack {
                    SettingLabel(
                        title: "Model",
                        subtitle: "The model used by this provider."
                    )
                    Spacer()
                    Text(preferences.isLoadingOpenCodeModels ? "Loading..." : "Unavailable")
                        .foregroundStyle(.secondary)
                        .frame(width: 220, alignment: .trailing)
                }
            } else {
                SettingsMenuRow(
                    title: "Model",
                    subtitle: "The model used by this provider.",
                    selection: modelBinding,
                    menuWidth: 220,
                    items: preferences.modelsForCurrentProvider.map { (id: $0.id, title: $0.displayName) }
                )
            }

            if preferences.modelsForCurrentProvider.contains(where: {
                $0.id == preferences.currentModelID
            }) {
                SettingsMenuRow(
                    title: "Default reasoning effort",
                    subtitle: "Initial effort for new chats with this model.",
                    selection: reasoningEffortBinding,
                    menuWidth: 160,
                    items: preferences.currentSupportedReasoningEfforts.map { (id: $0, title: $0.title) }
                )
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
                SettingsMenuRow(
                    title: "Search provider",
                    subtitle: "The service used for web searches and page reading.",
                    selection: $preferences.searchProvider,
                    menuWidth: 160,
                    items: QuickChatSearchProvider.allCases.map { (id: $0, title: $0.displayName) }
                )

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
                    SettingsMenuRow(
                        title: "Parallel mode",
                        subtitle: preferences.parallelSearchMode.description,
                        selection: $preferences.parallelSearchMode,
                        menuWidth: 160,
                        items: QuickChatParallelSearchMode.allCases.map { (id: $0, title: $0.displayName) }
                    )
                }

                PromptTemplateSetting(
                    text: $preferences.searchToolPrompt,
                    title: "Search tool prompt",
                    subtitle: "Appended to main system prompt, explaining use of search tool."
                )
            }

            SwitchSettingRow(
                isOn: $preferences.isDateTimeToolEnabled,
                title: "Date and time tool",
                subtitle: "Lets the model use get_date_time for the current date, time, weekday, and time zone. No API key needed."
            )

            // Keep Debug mode at the bottom of this page; add regular settings above it.
            SwitchSettingRow(
                isOn: $preferences.isDebugModeEnabled,
                title: "Debug mode",
                subtitle: "Shows additional options for testing Quick Chat."
            )

            if preferences.isDebugModeEnabled {
                SwitchSettingRow(
                    isOn: $preferences.alwaysKeepsWindowOpen,
                    title: "Always keep window open",
                    subtitle: "Keeps Quick Chat visible when it loses focus. Hide it with Escape while focused or left Command + right Command."
                )
            }
        }
    }
}

/// The cloud cleanup's editable prompt, with Quick Chat's placeholder
/// highlighting and help.
private struct CloudCleanupPromptSetting: View {
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingLabel(
                    title: "Cleanup prompt",
                    subtitle: "Sent to Groq or Cerebras as the system prompt; the transcript follows as the message."
                )
                Spacer()
                if text != DictateCloudCleanup.defaultPromptTemplate {
                    Button("Reset") {
                        text = DictateCloudCleanup.defaultPromptTemplate
                    }
                }
                PlaceholderHelpButton(
                    items: Self.helpItems,
                    footer: "Placeholders resolve on each dictation. Text between {#name} and {/name} is left out when that value is empty, so instructions about the screen or dictionary only go out when there is something to send.",
                    tokenWidth: 154,
                    accessibilityLabel: "Show available cleanup prompt placeholders"
                )
            }

            SettingsPlaceholderTextEditor(
                text: $text,
                accessibilityLabel: "Cleanup prompt",
                style: .knownTokens(DictateCloudCleanup.promptPlaceholders)
            )
            .settingsTextArea(accessibilityLabel: "Cleanup prompt")
        }
    }

    private static let helpItems = [
        PlaceholderHelpItem(token: "{dictionary}", description: "Your dictionary words, comma-separated; empty when the dictionary is off"),
        PlaceholderHelpItem(token: "{screen}", description: "Screen text read when you started dictating; empty when Use screen text is off or not ready in time"),
        PlaceholderHelpItem(token: "{app}", description: "The app you were dictating into"),
        PlaceholderHelpItem(token: "{#name} … {/name}", description: "A section kept only when that placeholder has a value, e.g. {#screen} … {/screen}"),
    ]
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

private struct DictateSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var preferences = DictatePreferences.shared
    @ObservedObject private var shortcutPreferences = DictateShortcutPreferences.shared
    @ObservedObject private var appleSpeechAssets = DictateAppleSpeechAssets.shared
    @ObservedObject private var superCleanupDownload = DictateSuperCleanupDownload.shared
    @ObservedObject private var phonon = DictatePhonon.shared
    @ObservedObject private var bark = DictateBark.shared
    @ObservedObject private var granite = DictateGranite.shared
    @ObservedObject private var cohereNano = DictateCohere.nano
    @ObservedObject private var cohereFull = DictateCohere.full
    @State private var handledInitialAppearance = false
    @State private var recordingSoundVolumeInput = String(
        DictatePreferences.shared.recordingSoundVolumePercent
    )

    private var validRecordingSoundVolumePercent: Int? {
        guard let percent = Int(recordingSoundVolumeInput), (1...100).contains(percent) else {
            return nil
        }
        return percent
    }

    private var recordingSoundVolumeRow: some View {
        HStack {
            SettingLabel(
                title: "Recording sound volume",
                subtitle: "Adjusts both cues without changing your Mac's volume."
            )
            Spacer()
            HStack(spacing: 4) {
                TextField("1–100", text: $recordingSoundVolumeInput)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(validRecordingSoundVolumePercent == nil ? Color.red : Color.primary)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.red, lineWidth: validRecordingSoundVolumePercent == nil ? 1 : 0)
                            .allowsHitTesting(false)
                    }
                    .frame(width: 64)
                    .settingsResignsFocusOnCommit()
                    .accessibilityLabel("Recording sound volume in percent")
                    .accessibilityHint("Enter a whole number from 1 to 100.")
                Text("%")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .onChange(of: recordingSoundVolumeInput) { _, _ in
            if let percent = validRecordingSoundVolumePercent {
                preferences.setRecordingSoundVolumePercent(percent)
            }
        }
    }

    private var modelBinding: Binding<String> {
        Binding(
            get: { preferences.currentModelID },
            set: { preferences.setModelID($0, for: preferences.provider) }
        )
    }

    private var apiKeyBinding: Binding<String> {
        Binding(
            get: { preferences.currentAPIKey },
            set: { preferences.setAPIKey($0, for: preferences.provider) }
        )
    }

    private var modelPicker: some View {
        modelMenuRow(
            title: "Model",
            subtitle: preferences.provider.isLocal
                ? "Choose the on-device speech model."
                : "The model used by this provider.",
            selection: modelBinding,
            models: preferences.modelsForCurrentProvider
        )
    }

    private func modelMenuRow(
        title: String,
        subtitle: String,
        selection: Binding<String>,
        models: [DictateModel]
    ) -> some View {
        SettingsMenuRow(
            title: title,
            subtitle: subtitle,
            selection: selection,
            menuWidth: 220
        ) {
            ForEach(models) { model in
                Text(model.displayName).tag(model.id)
            }
        }
    }

    /// Status and download rows for an on-device model, shared by offline
    /// mode and the offline fallback.
    @ViewBuilder
    private func localModelStatus(modelID: String) -> some View {
        if let model = DictateCohereModel(rawValue: modelID) {
            let backend = model == .nano ? cohereNano : cohereFull
            let supported = DictateCohereFiles.supported()
            HStack {
                SettingLabel(
                    title: "\(model.title) status",
                    subtitle: supported
                        ? backend.hasUpgrade
                            ? "A faster version that uses about half the memory is ready for this Mac. It downloads 1.13 GB and replaces the current 4.27 GB."
                            : "English · Apple silicon GPU · \(model.downloadSize) download. Audio stays on this Mac."
                        : "Requires an Apple silicon Mac."
                )
                Spacer()
                if supported {
                    Text(backend.statusText)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    if !backend.isInstalled || backend.hasUpgrade {
                        Button(backend.isInstalled ? "Get faster version" : "Download model") { backend.install() }
                            .disabled(backend.isInstalling)
                    }
                }
            }
            .task(id: modelID) {
                if preferences.provider == .localParakeet { await backend.prepareIfInstalled() }
            }
        }

        if modelID == DictateProviderCatalog.graniteLocal.id {
            HStack {
                SettingLabel(
                    title: "Granite Speech 5.0 status",
                    subtitle: granite.isInstalled
                        ? "Full 2B model · GPU · about 5 GB memory. Stays warm between dictations and unloads after two idle minutes."
                        : "Downloads the full 2B model (5 GB) and prepares it for this Mac once. Speech stays on this Mac."
                )
                Spacer()
                Text(granite.statusText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                if !granite.isInstalled {
                    Button("Set up model") { granite.install() }
                        .disabled(granite.isInstalling)
                }
            }
            .task(id: modelID) {
                granite.refresh()
                if granite.isInstalled { try? await granite.ensureReady() }
            }
        }

        if modelID == DictateProviderCatalog.phononLocal.id {
            HStack {
                SettingLabel(
                    title: "Phonon 2.5 status",
                    subtitle: "English · Apple Neural Engine. First setup prepares this Mac once. Fermion Research, based on NVIDIA Parakeet v3 (CC-BY-4.0)."
                )
                Spacer()
                Text(phonon.statusText).foregroundStyle(.secondary)
                if !DictatePhononModel.isInstalled {
                    Button("Download model") {
                        phonon.install()
                    }
                    .disabled(phonon.isPreparing)
                }
            }
            .task(id: modelID) {
                if DictatePhononModel.isInstalled { try? await phonon.ensureReady() }
            }
        }

        if modelID == DictateProviderCatalog.barkProLocal.id {
            HStack {
                SettingLabel(
                    title: "Bark 3.0 Pro status",
                    subtitle: bark.isInstalled
                        ? "English · GPU. Underdog Bark 3.0 Pro by Conway Research, based on NVIDIA Parakeet v3 (CC-BY-4.0)."
                        : "Downloads Bark 3.0 Pro (\(DictateBarkFiles.downloadDescription)) from Hugging Face once; it then runs on this Mac. Conway Research, based on NVIDIA Parakeet v3 (CC-BY-4.0)."
                )
                Spacer()
                if bark.isInstalled {
                    Text(bark.statusText).foregroundStyle(.secondary)
                } else {
                    Button {
                        bark.install()
                    } label: {
                        // Wide enough for both labels, so it doesn't resize mid-download.
                        Text(barkDownloadTitle)
                            .monospacedDigit()
                            .frame(width: 130)
                    }
                    .disabled(bark.isDownloading)
                }
            }
            .task(id: modelID) {
                bark.refresh()
                if bark.isInstalled { try? await bark.ensureReady() }
            }
            // A dictation tried before the download left this error behind.
            .onChange(of: bark.isInstalled) { _, installed in
                if installed, preferences.runtimeError == DictateBarkError.needsDownload.errorDescription {
                    preferences.clearRuntimeError()
                }
            }
            if case let .failed(message) = bark.download {
                inlineError("Download failed: \(message)")
            }
        }

        if modelID == DictateProviderCatalog.parakeetLocal.id {
            HStack {
                SettingLabel(
                    title: "On-device transcription status",
                    subtitle: "Parakeet TDT 0.6B v3 runs on this Mac; audio never leaves it."
                )
                Spacer()
                Text(preferences.parakeetStatusText)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var modelStatusText: String {
        switch preferences.provider {
        case .openRouter:
            return preferences.openRouterModelsStatusText
        case .smallestAI:
            return "Pulse Pro is the only Smallest.ai transcription model. English only."
        case .deepgram:
            return "Nova-3 and Nova-2 batch models. Nova-3 is recommended."
        case .cartesia:
            return "Ink 2 and Ink Preview stream while you speak, so the text is ready when you let go. Ink 2 is recommended."
        case .microsoftMAI:
            return "MAI-Transcribe-2-Streaming transcribes while you speak and finishes the last words when you let go. Requires a Microsoft Foundry deployment."
        case .mistral:
            return "Voxtral Mini Transcribe Realtime 3 streams while you speak, so only the last moment is left when you let go. If the stream fails, the recording goes to Voxtral Small Transcribe 3."
        case .fishAudio:
            return "Transcribe Stream 1 (preview) streams while you speak and commits each finished turn, so little is left when you let go. If the stream fails, the recording goes to Transcribe 1 Pro."
        case .elevenLabs:
            return "Scribe v3 Live streams while you speak, so only the last moment is left when you let go. If the stream fails, the recording goes to Scribe v3."
        case .gemini:
            return "Gemini Transcribe Live 1 streams while you speak and finishes about half a second after you let go. If the stream fails, the recording goes to Gemini Transcribe 1. With a free-tier key, Google uses what you dictate to improve its products."
        case .assemblyAI:
            return "Dictation API on Universal-3.5 Pro. Returns cleaned dictation ready to send."
        case .assemblyAISync:
            return "Sync transcription plus an on-device rewrite. Fast, private, English only."
        case .assemblyAIRealtime:
            return "STT 3.7 Realtime streams while you speak and finishes when you release. Uses Sync if the stream fails."
        case .apple:
            return "SpeechTranscriber is Apple's newer long-form model. It runs on this Mac and doesn't use your Dictionary."
        case .localParakeet:
            return "Parakeet, Phonon, Bark, Granite and Cohere run fully on this Mac. Granite uses the GPU and can recognize words from your Dictionary directly."
        }
    }

    private var dictionarySubtitle: String {
        guard preferences.dictionaryEnabled else {
            return "Off: no dictionary is sent. Your words are kept for when you turn it back on."
        }
        let base = "Comma-separated words and names to recognize. One dictionary, shared by every provider that supports it."
        if preferences.provider == .localParakeet,
           preferences.currentModelID == DictateProviderCatalog.graniteLocal.id {
            return base + " Granite uses words and names directly on this Mac, even with cleanup off. Shortcut expressions such as cmd+c are reserved for cleanup. Long lists are shortened for speed."
        }
        switch preferences.provider {
        case .cartesia:
            return base + " Cartesia uses the first 100 terms, up to 1,200 characters."
        case .assemblyAI, .assemblyAISync, .assemblyAIRealtime:
            return base + " AssemblyAI uses the first 100 terms."
        case .mistral:
            return base + " Mistral uses the first 100 terms as context."
        case .gemini:
            return base + " Gemini uses up to 1,000 terms."
        case .fishAudio:
            return base + " Fish Audio uses the first 100 terms of up to 32 characters while streaming."
        case .deepgram:
            guard preferences.currentModelID == DictateProviderCatalog.nova3.id else {
                return base + " Deepgram only uses it with Nova-3."
            }
            return base + " Deepgram uses the first 100 terms, up to about 500 tokens."
        case .openRouter, .smallestAI, .localParakeet, .microsoftMAI, .apple, .elevenLabs:
            return base + (preferences.cleanupModel == .superCleanup || preferences.cleanupModel == .superCleanupV11
                ? " Here it goes to Super Cleanup, which spells these words as written."
                : " Here it goes to the cloud cleanup, which spells these words as written.")
        }
    }

    /// API key, screen text, dictionary and prompt for a cloud cleanup;
    /// Groq and Cerebras share everything but the key.
    @ViewBuilder
    private func cloudCleanupSettings(_ service: DictateCloudCleanup.Service) -> some View {
        SettingsAPIKeyRow(
            title: "\(service.displayName) API Key",
            apiKey: Binding(
                get: { preferences.cleanupAPIKey(for: service) },
                set: { preferences.setCleanupAPIKey($0, for: service) }
            ),
            onSubmit: { preferences.prepareCleanup() }
        )
        if let error = preferences.cleanupAPIKeyStorageErrors[service.id] {
            inlineError(error)
        }
        SwitchSettingRow(
            isOn: $preferences.shortCleanupOnDevice,
            title: "Clean up short dictations on this Mac",
            subtitle: superCleanupDownload.isInstalled
                ? "Dictations under \(DictateCloudCleanup.onDeviceCharacterLimit) characters go to Super Cleanup instead of \(service.displayName): free, faster, and they never leave this Mac. Keeps Super Cleanup loaded."
                : "Needs Super Cleanup: pick it as the cleanup model once to download it, then switch back."
        )
        .disabled(!superCleanupDownload.isInstalled)
        .task { superCleanupDownload.refresh() }
        screenTextSettings(
            subtitle: "Reads your screen with on-device OCR when you start dictating and sends the text with the cleanup, so names and terms on screen are spelled right. Screen text is sent to \(service.displayName)."
        )
        // Models with no dictionary input of their own get
        // it only through this cleanup.
        if DictateDictionary.limits(for: preferences.provider, modelID: preferences.currentModelID) == nil {
            dictionaryEditor
        }
        CloudCleanupPromptSetting(text: $preferences.cloudCleanupPrompt)
    }

    /// The Modal proxy token the Gemma worker requires, then the same
    /// screen text and dictionary settings as the cloud cleanups.
    @ViewBuilder
    private var modalGemmaSettings: some View {
        ForEach([DictateModalProxyToken.Part.id, .secret], id: \.account) { part in
            SettingsAPIKeyRow(
                title: part == .id ? "Modal Token ID" : "Modal Token Secret",
                subtitle: part == .id
                    ? "A proxy auth token from Modal (Settings → Proxy Auth Tokens), starting wk-. Saved in Keychain."
                    : "The token's secret, starting ws-. Saved in Keychain.",
                apiKey: Binding(
                    get: { preferences.modalProxyToken(part) },
                    set: { preferences.setModalProxyToken($0, part) }
                )
            )
            if let error = preferences.cleanupAPIKeyStorageErrors[part.account] {
                inlineError(error)
            }
        }
        screenTextSettings(
            subtitle: "Reads your screen with on-device OCR when you start dictating and sends the text to your Modal worker with the transcript, so names and terms on screen are spelled right."
        )
        if DictateDictionary.limits(for: preferences.provider, modelID: preferences.currentModelID) == nil {
            dictionaryEditor
        }
    }

    private var barkDownloadTitle: String {
        if case let .downloading(fraction) = bark.download {
            return "Downloading \(Int(fraction * 100))%"
        }
        return "Download"
    }

    private var superCleanupDownloadTitle: String {
        if case let .downloading(fraction) = superCleanupDownload.state {
            return "Downloading \(Int(fraction * 100))%"
        }
        return "Download"
    }

    /// The screen text switch, shared by the cloud cleanups and Super
    /// Cleanup, with the permission prompt it needs.
    @ViewBuilder
    private func screenTextSettings(subtitle: String) -> some View {
        SwitchSettingRow(
            isOn: $preferences.screenContextEnabled,
            title: "Use screen text",
            subtitle: subtitle
        )
        // Loads the recognizer as soon as it will be used.
        .task(id: preferences.shouldCaptureScreenContext) {
            if preferences.shouldCaptureScreenContext {
                DictateScreenContext.warmUpRecognition()
            }
        }
        if preferences.screenContextEnabled, !DictateScreenContext.hasPermission {
            HStack {
                SettingLabel(
                    title: "Screen Recording permission",
                    subtitle: "Needed to read the screen. Turn on Super in System Settings, then quit and reopen Super."
                )
                Spacer()
                Button("Open Settings") {
                    DictateScreenContext.requestPermission()
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    /// The shared dictionary: under the provider when its API takes one,
    /// otherwise in the cloud cleanup section.
    private var dictionaryEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            SwitchSettingRow(
                isOn: $preferences.dictionaryEnabled,
                title: "Dictionary",
                subtitle: dictionarySubtitle
            )
            SettingsPlaceholderTextEditor(
                text: $preferences.dictionaryInput,
                accessibilityLabel: "Dictate dictionary",
                style: .plain,
                invalidText: !preferences.dictionaryIsValid
            )
            .settingsTextArea(accessibilityLabel: "Dictate dictionary")
            .disabled(!preferences.dictionaryEnabled)
        }
    }

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.dictateEnabled },
                    set: { appState.setDictateEnabled($0) }
                ),
                title: "Enable Dictate",
                subtitle: "Hold \(shortcutPreferences.shortcut.displayString) to record. Release and press it again immediately to keep recording, then press once more to transcribe and insert. Press Escape to discard."
            )
            .disabled(!appState.featurePermissionsGranted && !appState.dictateEnabled)

            SwitchSettingRow(
                isOn: $preferences.recordingSoundsEnabled,
                title: "Play recording sounds",
                subtitle: "Plays a cue when the microphone is ready and when recording ends to begin transcription."
            )

            if preferences.recordingSoundsEnabled {
                recordingSoundVolumeRow
            }

            SwitchSettingRow(
                isOn: $preferences.keepsAirPodsOnOtherDevices,
                title: "Keep AirPods on your iPhone",
                subtitle: "Dictating doesn't take AirPods or Beats from your iPhone. When they're the input, Dictate records with the Mac's microphone instead."
            )

            SwitchSettingRow(
                isOn: Binding(
                    get: { !preferences.useOnlineModels },
                    set: { preferences.setUseOnlineModels(!$0) }
                ),
                title: "Offline mode",
                    subtitle: "Choose an on-device model. After setup, dictation works without internet."
            )

            if preferences.useOnlineModels {
                SettingsMenuRow(
                    title: "Provider",
                    subtitle: "The transcription provider used by Dictate.",
                    selection: Binding(
                        get: { preferences.provider.keychainAccount },
                        set: { if $0 != preferences.provider.keychainAccount { preferences.provider = $0 } }
                    ),
                    menuWidth: 160
                ) {
                    ForEach(DictateProvider.pickerProviders) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }

            if preferences.provider == .assemblyAI
                || preferences.provider == .assemblyAISync
                || preferences.provider == .assemblyAIRealtime {
                SettingsMenuRow(
                    title: "AssemblyAI mode",
                    subtitle: "Realtime 3.7 transcribes while you speak and finishes on release. Dictation cleans up in the cloud; Sync transcribes the finished recording.",
                    selection: Binding(
                        get: {
                            DictateAssemblyAIMode.current(
                                provider: preferences.provider,
                                cleanupEnabled: preferences.isCleanupEnabled(for: .assemblyAISync)
                            ) ?? .dictation
                        },
                        set: {
                            let applied = $0.applied()
                            preferences.provider = applied.provider
                            if let cleanupEnabled = applied.cleanupEnabled {
                                preferences.setCleanupEnabled(cleanupEnabled, for: .assemblyAISync)
                            }
                        }
                    ),
                    menuWidth: 160
                ) {
                    ForEach(DictateAssemblyAIMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            if preferences.provider.requiresAPIKey {
                SettingsAPIKeyRow(
                    title: preferences.provider.apiKeyTitle,
                    apiKey: apiKeyBinding,
                    onSubmit: {
                        preferences.retryAPIKeyStorage(for: preferences.provider)
                        if preferences.provider == .openRouter {
                            preferences.refreshOpenRouterModels()
                        }
                    }
                )

                if let error = preferences.apiKeyStorageError {
                    inlineError(error)
                }
            }

            if preferences.provider != .assemblyAI
                && preferences.provider != .assemblyAISync
                && preferences.provider != .assemblyAIRealtime {
                SettingsModelAvailabilityRow(
                    title: "Available \(preferences.provider.displayName) models",
                    subtitle: modelStatusText,
                    isLoading: preferences.isLoadingOpenRouterModels,
                    isRefreshDisabled: preferences.isLoadingOpenRouterModels,
                    onRefresh: preferences.provider == .openRouter
                        ? { preferences.refreshOpenRouterModels() }
                        : nil
                )

                modelPicker
            }

            if preferences.provider == .assemblyAI {
                SettingsMenuRow(
                    title: "Rewrite mode",
                    subtitle: "Smart (default) resolves self-corrections and editing commands more accurately. Fast gives a lighter cleanup at the lowest latency.",
                    selection: $preferences.assemblyAIRewriteMode,
                    menuWidth: 160
                ) {
                    ForEach(DictateAssemblyAIRewriteMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            if preferences.provider == .assemblyAIRealtime {
                SettingsMenuRow(
                    title: "Realtime model",
                    subtitle: "Realtime-Agent delivers text sooner after release ($0.45/hour). Realtime costs $0.30/hour.",
                    selection: preferences.currentModelBinding(),
                    menuWidth: 240
                ) {
                    ForEach(preferences.models(for: .assemblyAIRealtime)) { model in
                        Text(model.displayName).tag(model.id)
                    }
                }
            }

            if preferences.provider == .microsoftMAI {
                SettingsTextFieldRow(
                    title: "Foundry resource",
                    subtitle: "Resource name or endpoint, e.g. my-resource or my-resource.services.ai.azure.com.",
                    placeholder: "my-resource",
                    text: $preferences.microsoftMAIResource
                )
                SettingsTextFieldRow(
                    title: "Deployment",
                    subtitle: "The name you gave the MAI-Transcribe-2-Streaming deployment in Foundry.",
                    placeholder: DictateMicrosoftMAI.defaultDeployment,
                    text: $preferences.microsoftMAIDeployment
                )
                SettingsMenuRow(
                    title: "Language",
                    subtitle: "Automatic supports mixed languages. Choose a language if detection gets it wrong.",
                    selection: $preferences.microsoftMAILanguage,
                    menuWidth: 200
                ) {
                    ForEach(DictateMicrosoftMAILanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                HStack {
                    SettingLabel(
                        title: "Microsoft Foundry setup",
                        subtitle: "Deploy MAI-Transcribe-2-Streaming, then enter the resource, deployment name and resource API key."
                    )
                    Spacer()
                    Link("Setup guide", destination: URL(string: "https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe-2-streaming-realtime")!)
                }
                if preferences.microsoftMAITarget == nil {
                    inlineError("Enter a valid Foundry resource name or secure resource-root URL and a deployment name to use Microsoft AI.")
                }
            }

            if preferences.provider == .apple {
                SettingsMenuRow(
                    title: "Language",
                    subtitle: "The language you dictate in.",
                    selection: $preferences.appleLocaleIdentifier,
                    menuWidth: 220
                ) {
                    Text("System (\(appleSpeechAssets.systemLanguageName))").tag("")
                    if !preferences.appleLocaleIdentifier.isEmpty,
                       !appleSpeechAssets.languages.contains(where: { $0.id == preferences.appleLocaleIdentifier }) {
                        // Keeps the stored choice selectable while the list loads.
                        Text(DictateAppleSpeech.languageName(Locale(identifier: preferences.appleLocaleIdentifier)))
                            .tag(preferences.appleLocaleIdentifier)
                    }
                    ForEach(appleSpeechAssets.languages) { language in
                        Text(language.name).tag(language.id)
                    }
                }

                HStack {
                    SettingLabel(
                        title: "On-device model",
                        subtitle: "Downloaded and kept up to date by macOS. Audio never leaves this Mac."
                    )
                    Spacer()
                    Text(appleSpeechAssets.statusText)
                        .foregroundStyle(.secondary)
                    switch appleSpeechAssets.status {
                    case .notInstalled, .failed:
                        Button("Download") {
                            appleSpeechAssets.install(preferences.appleSpeechSettings)
                        }
                    default:
                        EmptyView()
                    }
                }
                .task(id: [preferences.appleModelID, preferences.appleLocaleIdentifier]) {
                    await appleSpeechAssets.refresh(preferences.appleSpeechSettings)
                }
            }

            if preferences.provider == .cartesia {
                SettingsMenuRow(
                    title: "Language",
                    subtitle: "The language you dictate in.",
                    selection: $preferences.cartesiaLanguage,
                    menuWidth: 160
                ) {
                    ForEach(DictateCartesiaLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
            }

            if preferences.provider == .mistral {
                SettingsMenuRow(
                    title: "Language",
                    subtitle: "The language you dictate in. A set language is more accurate; Automatic detects it.",
                    selection: $preferences.mistralLanguage,
                    menuWidth: 160
                ) {
                    ForEach(DictateMistralLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                SettingsMenuRow(
                    title: "Streaming delay",
                    subtitle: "How far transcription trails your voice. Longer hears more before it commits to words, so it is more accurate, but leaves more to finish when you let go.",
                    selection: $preferences.mistralDelay,
                    menuWidth: 180
                ) {
                    ForEach(DictateMistralDelay.allCases) { delay in
                        Text(delay.displayName).tag(delay)
                    }
                }
            }

            if preferences.provider == .gemini {
                SettingsMenuRow(
                    title: "Language",
                    subtitle: "The language you dictate in. Automatic detects it, and suits mixed languages.",
                    selection: $preferences.geminiLanguage,
                    menuWidth: 160
                ) {
                    ForEach(DictateGeminiLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
            }

            if preferences.provider == .fishAudio {
                SettingsMenuRow(
                    title: "Turn splitting",
                    subtitle: "Finished turns are final while you speak, so less is left when you let go. Smart splits at finished thoughts, On pauses after a 1 s pause, and Off keeps one turn (still split every 60 s).",
                    selection: $preferences.fishAudioTurnMode,
                    menuWidth: 160
                ) {
                    ForEach(DictateFishAudioTurnMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }

            if DictateDictionary.limits(for: preferences.provider, modelID: preferences.currentModelID) != nil {
                dictionaryEditor
            }
            } else {
                modelPicker
                // Right under the model, so a missing download is seen first.
                if preferences.provider == .localParakeet {
                    localModelStatus(modelID: preferences.currentModelID)
                    if preferences.currentModelID == DictateProviderCatalog.graniteLocal.id {
                        dictionaryEditor
                    }
                }
            }

            if let error = preferences.runtimeError {
                inlineError(error)
            }

            DictateSavedRecordingsSettings()

            if preferences.cleanupAvailable {
                SwitchSettingRow(
                    isOn: Binding(
                        get: { preferences.isCleanupEnabled(for: preferences.provider) },
                        set: { preferences.setCleanupEnabled($0, for: preferences.provider) }
                    ),
                    title: "Clean up transcript",
                    subtitle: "Removes fillers, repeats, and self-corrections with an LLM after \(preferences.provider.displayName) finishes, before pasting. Off pastes its text as is."
                )

                if preferences.cleanupActive {
                    SettingsMenuRow(
                        title: "Cleanup model",
                        subtitle: preferences.cleanupModel.service.map {
                            "Qwen3.8 27B on \($0.displayName), reasoning off. Catches more, but the transcript is sent to \($0.displayName)."
                        } ?? (preferences.cleanupModel == .superCleanup
                            ? "Super's own Qwen3.5-2B fine-tune runs on this Mac with MLX, with the app, dictionary and screen text as context; transcripts never leave it."
                            : preferences.cleanupModel == .superCleanupV11
                            ? "Super's v11 Nanbeige 3B RPO fine-tune runs on this Mac with Metal 4, with the app, window, dictionary, screen and recent context; transcripts never leave it."
                            : preferences.cleanupModel == .modalGemma
                            ? "Experimental. Each dictation wakes a Gemma 4 26B GPU worker on your Modal account and sends it the transcript and context. The pill gives a small bump once it is ready; release before that and the transcript is pasted as is."
                            : "S1-mini by Superwhisper runs on this Mac; transcripts never leave it."),
                        selection: $preferences.cleanupModel,
                        menuWidth: 200
                    ) {
                        ForEach(DictateCleanupModel.allCases) { model in
                            Text(model.displayName).tag(model)
                        }
                    }

                    if let service = preferences.cleanupModel.service {
                        cloudCleanupSettings(service)
                    } else if preferences.cleanupModel == .modalGemma {
                        modalGemmaSettings
                    } else if preferences.cleanupModel == .superCleanupV11 {
                        HStack {
                            SettingLabel(
                                title: "Local rewrite status",
                                subtitle: DictateSuperCleanupNanbeige.isInstalled()
                                    ? "Super Cleanup v11 (Nanbeige 3B RPO) stays loaded while Super runs."
                                    : "Place the packed Nanbeige 3B Q4 bundle in \(DictateSuperCleanupNanbeige.modelDirectory().lastPathComponent) under Application Support."
                            )
                            Spacer()
                            Text(preferences.superCleanupV11StatusText)
                                .foregroundStyle(.secondary)
                        }
                        .task {
                            if DictateSuperCleanupNanbeige.isInstalled() {
                                try? await DictateSuperCleanupNanbeige.shared.ensureReady()
                            }
                        }
                        screenTextSettings(
                            subtitle: "Reads your screen with on-device OCR when you start dictating, so Super Cleanup v11 spells names and terms on screen right. The text never leaves this Mac."
                        )
                        if DictateDictionary.limits(for: preferences.provider, modelID: preferences.currentModelID) == nil {
                            dictionaryEditor
                        }
                    } else if preferences.cleanupModel == .superCleanup {
                        HStack {
                            SettingLabel(
                                title: "Local rewrite status",
                                subtitle: superCleanupDownload.isInstalled
                                    ? "Super Cleanup stays loaded while Super runs."
                                    : "Downloads Super Cleanup (about 850 MB) from Hugging Face once; it then runs on this Mac."
                            )
                            Spacer()
                            if superCleanupDownload.isInstalled {
                                Text(preferences.superCleanupStatusText)
                                    .foregroundStyle(.secondary)
                            } else {
                                Button {
                                    superCleanupDownload.start()
                                } label: {
                                    // Wide enough for both labels, so it doesn't resize mid-download.
                                    Text(superCleanupDownloadTitle)
                                        .monospacedDigit()
                                        .frame(width: 130)
                                }
                                .disabled(superCleanupDownload.isDownloading)
                            }
                        }
                        .task { superCleanupDownload.refresh() }
                        if case let .failed(message) = superCleanupDownload.state {
                            inlineError("Download failed: \(message)")
                        }
                        screenTextSettings(
                            subtitle: "Reads your screen with on-device OCR when you start dictating, so Super Cleanup spells names and terms on screen right. The text never leaves this Mac."
                        )
                        if DictateDictionary.limits(for: preferences.provider, modelID: preferences.currentModelID) == nil {
                            dictionaryEditor
                        }
                    } else {
                        HStack {
                            SettingLabel(
                                title: "Local rewrite status",
                                subtitle: "S1-mini stays loaded while Super runs."
                            )
                            Spacer()
                            Text(preferences.s1MiniStatusText)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            SwitchSettingRow(
                isOn: $preferences.saveDictationsForTraining,
                title: "Save dictations for training",
                subtitle: "Keeps each dictation with its app, window title, field, full and compact screen text, and your edits after pasting, in a file on this Mac to train Super Cleanup. Nothing leaves this Mac."
            )
            if preferences.saveDictationsForTraining {
                SwitchSettingRow(
                    isOn: $preferences.saveDictationAudio,
                    title: "Save dictation audio",
                    subtitle: "Keeps the full recording and recognizer input as lossless WAV files, plus a compact M4A copy (about 14 MB a minute at 48 kHz). Nothing leaves this Mac."
                )
            }

            if preferences.useOnlineModels && preferences.provider != .apple {
                SwitchSettingRow(
                    isOn: $preferences.parakeetOfflineFallback,
                    title: "Offline fallback",
                    subtitle: "When the cloud can't be reached, transcribe on this Mac with the fallback model instead of failing."
                )
                if preferences.offlineFallbackActive {
                    modelMenuRow(
                        title: "Fallback model",
                        subtitle: "The on-device model the offline fallback uses; the same models as offline mode.",
                        selection: $preferences.offlineFallbackModelID,
                        models: DictateProviderCatalog.models(for: .localParakeet)
                    )
                    localModelStatus(modelID: preferences.offlineFallbackModelID)
                }
            }

            if preferences.provider == .localParakeet,
               DictateCohereModel(rawValue: preferences.currentModelID) == nil {
                SwitchSettingRow(
                    isOn: $preferences.localChunkedTranscriptionEnabled,
                    title: "Transcribe while you speak",
                    subtitle: preferences.currentModelID == DictateProviderCatalog.graniteLocal.id
                        ? "Updates the transcript while you speak, keeping longer audio context, so letting go only finishes the remaining words."
                        : "Works through the recording in blocks of about 6 seconds, cut at pauses, so letting go only finishes the last few seconds."
                )
            }

            DictateShortcutRecorderRow(
                subtitle: "Hold to record. Release and press again immediately to keep recording, then press once more to transcribe and insert.",
                shortcut: shortcutPreferences.shortcut,
                onRecord: saveShortcut,
                onRecordingActiveChange: { isRecording in
                    SuperGlobalHotKeyController.shared.setShortcutRecordingActive(isRecording)
                }
            )

            DictateShortcutRecorderRow(
                title: "Hands-free switch",
                subtitle: "While holding the dictation shortcut, press this to latch hands-free recording — you can then let go. Press the dictation shortcut once more to transcribe and insert.",
                shortcut: shortcutPreferences.handsFreeShortcut,
                onRecord: saveHandsFreeShortcut,
                onRecordingActiveChange: { isRecording in
                    SuperGlobalHotKeyController.shared.setShortcutRecordingActive(isRecording)
                },
                resetShortcut: .defaultRightCommand,
                resetAccessibilityLabel: "Reset hands-free switch to Right Command"
            )

            SettingsMenuRow(
                title: "Dictation indicator",
                subtitle: "Choose a pill or a voice-reactive glow along the focused window.",
                selection: $preferences.indicatorStyle,
                menuWidth: 160
            ) {
                ForEach(DictateIndicatorStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }

            SuperKeyboardShortcutSettingRow(action: .addToDictationDictionary)

            SwitchSettingRow(
                isOn: $preferences.copyTranscriptToClipboard,
                title: "Copy transcript to clipboard",
                subtitle: "Also keeps the inserted transcript on the clipboard instead of restoring its previous contents."
            )

            HStack {
                SettingLabel(
                    title: "Microphone access",
                    subtitle: "Required for transcription."
                )
                Spacer()
                Text(appState.dictateMicrophoneStatusText)
                    .foregroundStyle(.secondary)
                Button("Open Settings") {
                    appState.openMicrophonePrivacySettings()
                }
            }
        }
        .onAppear(perform: refreshOpenRouterModelsIfNeeded)
    }

    @ViewBuilder
    private func inlineError(_ message: String) -> some View {
        Text(redactedErrorMessage(message))
            .font(.caption)
            .foregroundStyle(.red)
    }

    private func redactedErrorMessage(_ message: String) -> String {
        DictateProvider.allCases.reduce(message) { result, provider in
            let apiKey = preferences.apiKey(for: provider).trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard !apiKey.isEmpty else { return result }
            return result.replacingOccurrences(of: apiKey, with: "[redacted]")
        }
    }

    private func saveShortcut(_ candidate: DictateShortcut) -> String? {
        if let sharedShortcut = candidate.sharedShortcut {
            let settings = SuperSettings.shared
            if let action = SuperShortcutAction.allCases.first(where: {
                settings.isShortcutActive(for: $0)
                    && ($0 != .pastePlainText || appState.purePasteEnabled)
                    && settings.shortcut(for: $0) == sharedShortcut
            }) {
                return "Already used by \(action.title)."
            }
            if let reserved = WindowManagementController.reservedShortcutDescription(
                for: sharedShortcut
            ) {
                return "\(reserved) is reserved for Window Management."
            }
        }

        return shortcutPreferences.setShortcut(candidate)
    }

    private func saveHandsFreeShortcut(_ candidate: DictateShortcut) -> String? {
        if let sharedShortcut = candidate.sharedShortcut {
            let settings = SuperSettings.shared
            if let action = SuperShortcutAction.allCases.first(where: {
                settings.isShortcutActive(for: $0)
                    && ($0 != .pastePlainText || appState.purePasteEnabled)
                    && settings.shortcut(for: $0) == sharedShortcut
            }) {
                return "Already used by \(action.title)."
            }
            if let reserved = WindowManagementController.reservedShortcutDescription(
                for: sharedShortcut
            ) {
                return "\(reserved) is reserved for Window Management."
            }
        }

        return shortcutPreferences.setHandsFreeShortcut(candidate)
    }

    private func refreshOpenRouterModelsIfNeeded() {
        guard !handledInitialAppearance else { return }
        handledInitialAppearance = true
        guard preferences.provider == .openRouter,
              !preferences.isLoadingOpenRouterModels else { return }
        preferences.refreshOpenRouterModels()
    }
}

private struct AppWheelSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.appWheelEnabled },
                    set: { appState.setAppWheelEnabled($0) }
                ),
                title: "Enable App Wheel",
                subtitle: "Opens a wheel of your running apps around the cursor, so you can switch between them."
            )
            .disabled(!appState.featurePermissionsGranted)

            AppWheelShortcutRow()

            SwitchSettingRow(
                isOn: $settings.appWheelFourFingerHoldEnabled,
                title: "Hold four fingers on the trackpad",
                subtitle: "Slide the fingers to move the pointer and lift them to switch. Tap a fifth finger for Pin on Top, Quit, Force Quit, Minimize and Primary Screen. Works best with four-finger swipes turned off in Trackpad settings."
            )

            HStack(spacing: 12) {
                SettingLabel(
                    title: "Learned positions",
                    subtitle: "Apps settle where you choose them most, and keep those spots as other apps open and close."
                )
                Spacer()
                Button("Forget") {
                    settings.appWheelPlacementMemory = AppWheelPlacementMemory()
                }
                .disabled(settings.appWheelPlacementMemory.isEmpty)
                .accessibilityLabel("Forget learned App Wheel positions")
            }
        }
    }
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

private struct TrackpadCornersSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared
    @ObservedObject private var settings = SuperSettings.shared
    @State private var sizeInput = String(SuperSettings.shared.trackpadCornerSize)

    private static let actionSections = [
        StableMenuPicker<TrackpadCornerAction>.Section(
            items: [(id: .disabled, title: TrackpadCornerAction.disabled.title)]
        ),
    ] + TrackpadCornerAction.sections.map { section in
        StableMenuPicker<TrackpadCornerAction>.Section(
            title: section.title,
            items: section.actions.map { (id: $0, title: $0.title) }
        )
    }

    private var validSize: Int? {
        Int(sizeInput).flatMap { TrackpadCornerLayout.sizeRange.contains($0) ? $0 : nil }
    }

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.trackpadCornersEnabled },
                    set: { appState.setTrackpadCornersEnabled($0) }
                ),
                title: "Enable trackpad corners",
                subtitle: "Double-tap a corner of the built-in trackpad with one finger."
            )
            .disabled(!appState.featurePermissionsGranted)

            ForEach(TrackpadCorner.allCases, id: \.self) { corner in
                HStack {
                    Image(systemName: corner.symbolName)
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    Text(corner.title)
                    Spacer()
                    StableMenuPicker(
                        label: "\(corner.title) corner",
                        sections: Self.actionSections,
                        selection: Binding(
                            get: { settings.trackpadCornerActions[corner] ?? .disabled },
                            set: { settings.trackpadCornerActions[corner] = $0 }
                        ),
                        maximumWidth: 240
                    )
                    .fixedSize()
                }
            }

            sizeRow

            TrackpadPadView(layout: settings.trackpadCornerLayout, actions: settings.trackpadCornerActions)
                .aspectRatio(TrackpadPadView.aspectRatio, contentMode: .fit)
        }
    }

    private var sizeRow: some View {
        HStack {
            SettingLabel(
                title: "Corner size",
                subtitle: "How far each corner’s area reaches along the edges."
            )
            Spacer()
            HStack(spacing: 4) {
                TextField("5–35", text: $sizeInput)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(validSize == nil ? Color.red : Color.primary)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.red, lineWidth: validSize == nil ? 1 : 0)
                            .allowsHitTesting(false)
                    }
                    .frame(width: 48)
                    .settingsResignsFocusOnCommit()
                    .accessibilityLabel("Corner size in millimetres")
                    .accessibilityHint("Enter a whole number from 5 to 35.")
                Text("mm")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Stepper("Corner size", value: $settings.trackpadCornerSize, in: TrackpadCornerLayout.sizeRange)
                    .labelsHidden()
            }
        }
        .onChange(of: sizeInput) { _, _ in
            if let validSize, validSize != settings.trackpadCornerSize {
                settings.trackpadCornerSize = validSize
            }
        }
        .onChange(of: settings.trackpadCornerSize) { _, size in
            if validSize != size {
                sizeInput = String(size)
            }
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

            SuperKeyboardShortcutSettingRow(action: .timedNoSleepLidClose)
        }
    }
}

private struct MaxFanSpeedSettingsView: View {
    @ObservedObject private var settings = SuperSettings.shared

    var body: some View {
        SettingsPage {
            ReminderDelaySettingRow(
                title: "Reminder",
                subtitle: "Reminds you after either manual fan speed has stayed enabled.",
                selection: $settings.maxFanSpeedReminderDelay
            )

            SuperKeyboardShortcutSettingRow(action: .toggleMaxFanSpeed)
            SuperKeyboardShortcutSettingRow(action: .toggleLowerFanSpeed)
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

                SettingsPlaceholderTextEditor(
                    text: $settings.clipboardJSScript,
                    accessibilityLabel: "Clipboard JavaScript",
                    style: .plain,
                    font: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                    disablesAutomaticTextSubstitutions: true
                )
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

private struct AgentQuotaUsageSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.agentQuotaUsageEnabled },
                    set: { appState.setAgentQuotaUsageEnabled($0) }
                ),
                title: "Show quota in the menu bar",
                subtitle: "Shows how much Codex, Claude Code, and Antigravity quota is left, using the logins already on this Mac. Refreshes every 2 minutes and whenever it opens."
            )

            SuperKeyboardShortcutSettingRow(action: .showAgentQuotaUsage)
        }
    }
}

private struct PreventAppleMusicSettingsView: View {
    @ObservedObject private var appState = SuperAppState.shared

    var body: some View {
        SettingsPage {
            SwitchSettingRow(
                isOn: Binding(
                    get: { appState.preventAppleMusicEnabled },
                    set: { appState.setPreventAppleMusicEnabled($0) }
                ),
                title: "Prevent Apple Music from opening",
                subtitle: "Stops AirPods and media keys from unexpectedly opening Music."
            )

            Text("Apple Music is closed while this is on, including if you open it yourself. Turn this off to use Music.")
                .font(.callout)
                .foregroundStyle(.secondary)

            Text("Other apps keep their normal play/pause controls. Works while Super is running.")
                .font(.callout)
                .foregroundStyle(.secondary)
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

            SwitchSettingRow(
                isOn: $settings.contextMenuTranscribeEnabled,
                title: "Transcribe",
                subtitle: "Shows Transcribe for audio and video files. It uses Dictate’s current provider and model, without cleanup, and copies the transcript to the clipboard."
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

            UpdateSettingsRows(appName: "Super")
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
