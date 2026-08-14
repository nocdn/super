import AppKit
import Combine
import SwiftUI

private enum SettingsLayout {
    static let windowWidth: CGFloat = 720
    static let windowHeight: CGFloat = 440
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
        case .brightScreen: return "Bright Screen"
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

private struct SettingsTextAreaStyle: ViewModifier {
    let accessibilityLabel: String

    func body(content: Content) -> some View {
        content
            .frame(minHeight: 130)
            .padding(4)
            .background(.background)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .stroke(.separator)
            }
            .padding(.top, 6)
            .accessibilityLabel(accessibilityLabel)
    }
}

private extension View {
    func settingsTextArea(accessibilityLabel: String) -> some View {
        modifier(SettingsTextAreaStyle(accessibilityLabel: accessibilityLabel))
    }
}

struct SwitchSettingRow: View {
    @Binding var isOn: Bool
    let title: String
    let subtitle: String

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel(title)
        }
        .frame(maxWidth: .infinity)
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

            KeyboardShortcutSettingRow(action: .toggleMiniBrowser)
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
                .accessibilityLabel("New chat timeout in seconds")
            }

            SwitchSettingRow(
                isOn: $preferences.automaticallyCollapsesAgentWork,
                title: "Automatically collapse model work",
                subtitle: "Collapses reasoning and tool activity when a response finishes."
            )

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
                        .accessibilityLabel(preferences.provider.apiKeyTitle)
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
                        width: preferences.provider == .openCode ? 220 : 160,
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
                subtitle: "Allows the model to search and read the live web."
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
                        .accessibilityLabel(preferences.searchProvider.apiKeyTitle)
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

    @State private var showsHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SettingLabel(title: title, subtitle: subtitle)

                Spacer()

                Button {
                    showsHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .padding(.leading, 4)
                .buttonStyle(.borderless)
                .help("Show available placeholders")
                .accessibilityLabel("Show available prompt placeholders")
                .popover(isPresented: $showsHelp, arrowEdge: .trailing) {
                    VStack(alignment: .leading, spacing: 10) {
                        placeholderRow(
                            "{dateTime}",
                            description: "The current local date and time"
                        )
                        placeholderRow(
                            "{date-{ ... }}",
                            description: "Custom date; supports DD, MM, YY, YYYY, hh, mm, and ss with - _ . or : separators"
                        )
                        placeholderRow(
                            "{date}",
                            description: "The current local date"
                        )
                        placeholderRow(
                            "{time}",
                            description: "The current local time"
                        )
                        placeholderRow(
                            "{weekday}",
                            description: "The current weekday"
                        )
                        placeholderRow(
                            "{timeZone}",
                            description: "The current time zone identifier"
                        )
                        placeholderRow(
                            "{locale}",
                            description: "The current locale identifier"
                        )
                        placeholderRow(
                            "{provider}",
                            description: "The selected LLM provider"
                        )
                        placeholderRow(
                            "{model}",
                            description: "The selected model"
                        )
                        placeholderRow(
                            "{reasoningEffort}",
                            description: "The selected reasoning effort"
                        )
                        placeholderRow(
                            "{searchProvider}",
                            description: "The search provider, or Disabled"
                        )
                        placeholderRow(
                            "{app}",
                            description: "The application focused before Quick Chat opened"
                        )
                        placeholderRow(
                            "{window}",
                            description: "That application's focused window title"
                        )
                        placeholderRow(
                            "{selectedText}",
                            description: "Text selected before Quick Chat opened"
                        )
                        placeholderRow(
                            "{clipboard}",
                            description: "Current plain-text clipboard contents"
                        )
                        placeholderRow(
                            "{attachmentCount}",
                            description: "Number of attachments in the current message"
                        )
                        placeholderRow(
                            "{attachmentNames}",
                            description: "Attachment file names in the current message"
                        )
                        placeholderRow(
                            "{chatStartedAt}",
                            description: "The date and time this conversation started"
                        )
                        placeholderRow(
                            "{userName}",
                            description: "The current macOS user's name"
                        )
                        placeholderRow(
                            "{computerName}",
                            description: "This Mac's network name"
                        )
                        Text("Placeholders resolve when a message is sent. Clipboard and selected text are limited to 20,000 characters.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding()
                    .frame(width: 470, alignment: .leading)
                }
            }

            PromptTemplateTextEditor(
                text: $text,
                accessibilityLabel: title
            )
            .settingsTextArea(accessibilityLabel: title)
        }
    }

    private func placeholderRow(_ placeholder: String, description: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(placeholder)
                .font(.system(.body, design: .monospaced))
                .frame(width: 154, alignment: .leading)
            Text(description)
                .foregroundStyle(.secondary)
        }
    }
}

private struct PromptTemplateTextEditor: NSViewRepresentable {
    @Binding var text: String
    let accessibilityLabel: String

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else {
            return scrollView
        }
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        textView.delegate = context.coordinator
        textView.string = text
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 1, height: 3)
        textView.setAccessibilityLabel(accessibilityLabel)
        context.coordinator.applyHighlight(to: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? NSTextView else { return }
        textView.setAccessibilityLabel(accessibilityLabel)
        if textView.string != text {
            textView.string = text
        }
        context.coordinator.applyHighlight(to: textView)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        private let placeholderColor = NSColor(
            srgbRed: 0,
            green: 137 / 255,
            blue: 243 / 255,
            alpha: 1
        )
        private let dateFormatColor = NSColor.systemPink
        private let placeholderExpression: NSRegularExpression
        private let customDateExpression: NSRegularExpression
        private var isApplyingHighlight = false

        init(text: Binding<String>) {
            self.text = text
            let pattern = QuickChatPromptTemplate.supportedPlaceholders
                .map(NSRegularExpression.escapedPattern(for:))
                .joined(separator: "|")
            placeholderExpression = try! NSRegularExpression(pattern: pattern)
            customDateExpression = try! NSRegularExpression(
                pattern: #"\{date-\{([^{}\r\n]*)\}\}"#
            )
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingHighlight,
                  let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
            applyHighlight(to: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            updateTypingAttributes(in: textView)
        }

        func applyHighlight(to textView: NSTextView) {
            guard !isApplyingHighlight,
                  let storage = textView.textStorage else { return }
            isApplyingHighlight = true
            defer { isApplyingHighlight = false }

            let fullRange = NSRange(location: 0, length: storage.length)
            if fullRange.length > 0 {
                storage.beginEditing()
                storage.addAttributes(
                    [
                        .foregroundColor: NSColor.labelColor,
                        .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                    ],
                    range: fullRange
                )
                for match in placeholderExpression.matches(
                    in: storage.string,
                    range: fullRange
                ) {
                    storage.addAttribute(
                        .foregroundColor,
                        value: placeholderColor,
                        range: match.range
                    )
                }
                for match in customDateExpression.matches(
                    in: storage.string,
                    range: fullRange
                ) {
                    storage.addAttribute(
                        .foregroundColor,
                        value: placeholderColor,
                        range: match.range
                    )
                    let formatRange = match.range(at: 1)
                    storage.addAttribute(
                        .foregroundColor,
                        value: dateFormatColor,
                        range: NSRange(
                            location: formatRange.location - 1,
                            length: formatRange.length + 2
                        )
                    )
                }
                storage.endEditing()
            }
            updateTypingAttributes(in: textView)
        }

        private func updateTypingAttributes(in textView: NSTextView) {
            let selectedRange = textView.selectedRange()
            let fullRange = NSRange(location: 0, length: textView.string.utf16.count)
            let fixedMatches = placeholderExpression.matches(
                in: textView.string,
                range: fullRange
            )
            let customDateMatches = customDateExpression.matches(
                in: textView.string,
                range: fullRange
            )
            let isInsidePlaceholder = selectedRange.length == 0
                && (fixedMatches.contains {
                    NSLocationInRange(selectedRange.location, $0.range)
                } || customDateMatches.contains {
                    NSLocationInRange(selectedRange.location, $0.range)
                })
            let isInsideDateFormat = selectedRange.length == 0
                && customDateMatches.contains {
                    let formatRange = $0.range(at: 1)
                    return NSLocationInRange(
                        selectedRange.location,
                        NSRange(
                            location: formatRange.location - 1,
                            length: formatRange.length + 2
                        )
                    )
                }

            var attributes = textView.typingAttributes
            attributes[.font] = NSFont.systemFont(ofSize: NSFont.systemFontSize)
            if isInsideDateFormat {
                attributes[.foregroundColor] = dateFormatColor
            } else if isInsidePlaceholder {
                attributes[.foregroundColor] = placeholderColor
            } else {
                attributes[.foregroundColor] = NSColor.labelColor
            }
            textView.typingAttributes = attributes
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

            KeyboardShortcutSettingRow(action: .toggleNoSleepLidClose)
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

            KeyboardShortcutSettingRow(action: .toggleMaxFanSpeed)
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
            }

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Input")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    TextField("", text: $testInput, axis: .vertical)
                        .lineLimit(3...5)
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
                KeyboardShortcutSettingRow(action: .pastePlainText)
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
