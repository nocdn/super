import Foundation

nonisolated enum QuickChatProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case fireworks
    case openAI = "openai"
    case openCode = "opencode"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fireworks: return "Fireworks"
        case .openAI: return "OpenAI"
        case .openCode: return "OpenCode"
        }
    }

    var apiKeyTitle: String {
        "\(displayName) API Key"
    }
}

nonisolated enum QuickChatSearchProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case firecrawl
    case parallel

    var id: Self { self }

    var displayName: String {
        switch self {
        case .firecrawl: return "Firecrawl"
        case .parallel: return "Parallel"
        }
    }

    var apiKeyTitle: String {
        "\(displayName) API Key"
    }
}

nonisolated enum QuickChatParallelSearchMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case turbo
    case fast
    case basic
    case advanced

    var id: Self { self }

    var displayName: String {
        switch self {
        case .turbo: return "Turbo"
        case .fast: return "Fast"
        case .basic: return "Basic"
        case .advanced: return "Advanced"
        }
    }

    var description: String {
        switch self {
        case .turbo:
            return "About 250 ms and $1 per 1,000 requests. Lowest latency for simple lookups."
        case .fast:
            return "About 700 ms and $1 per 1,000 requests. Recommended for interactive agents."
        case .basic:
            return "About 1 second and $5 per 1,000 requests. Returns extended snippets."
        case .advanced:
            return "About 3 seconds and $5 per 1,000 requests. Highest-quality multi-hop search."
        }
    }
}

nonisolated struct QuickChatSearchConfiguration: Sendable {
    let provider: QuickChatSearchProvider
    let apiKey: String
    let prompt: String
    let parallelMode: QuickChatParallelSearchMode
}

nonisolated struct QuickChatCapturedPromptContext: Sendable {
    static let empty = QuickChatCapturedPromptContext(
        app: "",
        window: "",
        selectedText: ""
    )

    let app: String
    let window: String
    let selectedText: String
}

nonisolated struct QuickChatPromptRuntimeContext: Sendable {
    let captured: QuickChatCapturedPromptContext
    let clipboard: String
    let attachmentCount: Int
    let attachmentNames: [String]
    let chatStartedAt: Date
}

nonisolated enum QuickChatPromptTemplate {
    static let supportedPlaceholders = [
        "{dateTime}",
        "{date}",
        "{time}",
        "{weekday}",
        "{timeZone}",
        "{locale}",
        "{provider}",
        "{model}",
        "{reasoningEffort}",
        "{searchProvider}",
        "{app}",
        "{window}",
        "{selectedText}",
        "{clipboard}",
        "{attachmentCount}",
        "{attachmentNames}",
        "{chatStartedAt}",
        "{userName}",
        "{computerName}",
    ]
    static let maximumExternalTextCharacters = 20_000

    private static let customDatePrefix = "{date-{"
    private static let dateFormatTokens: [(token: String, dateFormat: String)] = [
        ("YYYY", "yyyy"),
        ("YY", "yy"),
        ("DD", "dd"),
        ("MM", "MM"),
        ("hh", "HH"),
        ("mm", "mm"),
        ("ss", "ss"),
    ]
    private static let dateFormatSeparators = CharacterSet(charactersIn: "-_.:")

    private enum CustomDateFormatParseResult {
        case valid(String)
        case missingSeparator
        case unsupportedSymbol
    }

    struct Context: Sendable {
        let date: Date
        let provider: String
        let model: String
        let reasoningEffort: String
        let searchProvider: String
        let runtime: QuickChatPromptRuntimeContext
        let userName: String
        let computerName: String
    }

    static func resolve(_ template: String, context: Context) -> String {
        let attachmentNames = context.runtime.attachmentNames.isEmpty
            ? "None"
            : context.runtime.attachmentNames.joined(separator: ", ")
        let replacements = [
            "{dateTime}": localizedDateTime(context.date),
            "{date}": localizedDate(context.date),
            "{time}": localizedTime(context.date),
            "{weekday}": weekday(context.date),
            "{timeZone}": TimeZone.current.identifier,
            "{locale}": Locale.current.identifier,
            "{provider}": context.provider,
            "{model}": context.model,
            "{reasoningEffort}": context.reasoningEffort,
            "{searchProvider}": context.searchProvider,
            "{app}": context.runtime.captured.app.isEmpty
                ? "Unavailable" : context.runtime.captured.app,
            "{window}": context.runtime.captured.window.isEmpty
                ? "Unavailable" : context.runtime.captured.window,
            "{selectedText}": context.runtime.captured.selectedText,
            "{clipboard}": context.runtime.clipboard,
            "{attachmentCount}": String(context.runtime.attachmentCount),
            "{attachmentNames}": attachmentNames,
            "{chatStartedAt}": localizedDateTime(context.runtime.chatStartedAt),
            "{userName}": context.userName,
            "{computerName}": context.computerName,
        ]

        let resolved = replacingCustomDates(in: template, date: context.date)
        let pattern = supportedPlaceholders
            .map(NSRegularExpression.escapedPattern(for:))
            .joined(separator: "|")
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return resolved
        }
        let source = resolved as NSString
        let fullRange = NSRange(location: 0, length: source.length)
        let result = NSMutableString(string: resolved)
        for match in expression.matches(in: resolved, range: fullRange).reversed() {
            let placeholder = source.substring(with: match.range)
            guard let value = replacements[placeholder] else { continue }
            result.replaceCharacters(in: match.range, with: value)
        }
        return result as String
    }

    static func boundedExternalText(_ value: String?) -> String {
        guard let value else { return "" }
        guard value.count > maximumExternalTextCharacters else { return value }
        return String(value.prefix(maximumExternalTextCharacters))
            + "\n[Content truncated by Super]"
    }

    private static func localizedDateTime(_ date: Date) -> String {
        DateFormatter.localizedString(
            from: date,
            dateStyle: .long,
            timeStyle: .short
        )
    }

    private static func localizedDate(_ date: Date) -> String {
        DateFormatter.localizedString(
            from: date,
            dateStyle: .long,
            timeStyle: .none
        )
    }

    private static func localizedTime(_ date: Date) -> String {
        DateFormatter.localizedString(
            from: date,
            dateStyle: .none,
            timeStyle: .short
        )
    }

    private static func weekday(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = .current
        formatter.dateFormat = "EEEE"
        return formatter.string(from: date)
    }

    private static func replacingCustomDates(in template: String, date: Date) -> String {
        var result = ""
        var index = template.startIndex

        while index < template.endIndex {
            guard template[index...].hasPrefix(customDatePrefix) else {
                result.append(template[index])
                index = template.index(after: index)
                continue
            }

            let formatStart = template.index(index, offsetBy: customDatePrefix.count)
            guard let formatClose = template[formatStart...].firstIndex(of: "}") else {
                result.append(contentsOf: template[index...])
                break
            }
            let outerClose = template.index(after: formatClose)
            guard outerClose < template.endIndex, template[outerClose] == "}" else {
                result.append(contentsOf: template[index...])
                break
            }

            let friendlyFormat = String(template[formatStart..<formatClose])
            guard case let .valid(dateFormat) = parseCustomDateFormat(friendlyFormat) else {
                result.append(contentsOf: template[index...outerClose])
                index = template.index(after: outerClose)
                continue
            }
            result.append(customFormattedDate(date, format: dateFormat))
            index = template.index(after: outerClose)
        }

        return result
    }

    private static func parseCustomDateFormat(
        _ friendlyFormat: String
    ) -> CustomDateFormatParseResult {
        var result = ""
        var index = friendlyFormat.startIndex
        var previousItemWasToken = false
        var containsToken = false

        while index < friendlyFormat.endIndex {
            let remainder = friendlyFormat[index...]
            if let match = dateFormatTokens.first(where: { remainder.hasPrefix($0.token) }) {
                guard !previousItemWasToken else { return .missingSeparator }
                result += match.dateFormat
                index = friendlyFormat.index(index, offsetBy: match.token.count)
                previousItemWasToken = true
                containsToken = true
                continue
            }

            let character = friendlyFormat[index]
            guard character.unicodeScalars.allSatisfy(dateFormatSeparators.contains) else {
                return .unsupportedSymbol
            }
            result.append(character)
            index = friendlyFormat.index(after: index)
            previousItemWasToken = false
        }

        return containsToken ? .valid(result) : .unsupportedSymbol
    }

    private static func customFormattedDate(_ date: Date, format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}

nonisolated struct QuickChatModel: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
    let pickerDisplayName: String
    let reasoningEfforts: [QuickChatReasoningEffort]
    let supportsAttachments: Bool
    let supportsTools: Bool

    init(
        id: String,
        displayName: String,
        pickerDisplayName: String? = nil,
        reasoningEfforts: [QuickChatReasoningEffort] = [],
        supportsAttachments: Bool = true,
        supportsTools: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.pickerDisplayName = pickerDisplayName ?? displayName
        self.reasoningEfforts = reasoningEfforts
        self.supportsAttachments = supportsAttachments
        self.supportsTools = supportsTools
    }
}

nonisolated enum QuickChatReasoningEffort: String, CaseIterable, Identifiable, Codable, Sendable {
    case automatic = "default"
    case max
    case xhigh
    case high
    case medium
    case low
    case minimal
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Default"
        case .max: return "Max"
        case .xhigh: return "XHigh"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .minimal: return "Minimal"
        case .none: return "None"
        }
    }
}

/// The single catalog for provider labels, model slugs, defaults, and capabilities.
/// Settings and request construction both resolve through this catalog so they cannot drift.
nonisolated enum QuickChatProviderCatalog {
    static let fireworksKimiK3 = QuickChatModel(
        id: "accounts/fireworks/models/kimi-k3",
        displayName: "Kimi K3",
        reasoningEfforts: [.max, .high, .low]
    )
    static let openAIGPT56Sol = QuickChatModel(
        id: "gpt-5.6-sol",
        displayName: "GPT-5.6 Sol",
        reasoningEfforts: [.max, .xhigh, .high, .medium, .low, .none]
    )

    static func models(for provider: QuickChatProvider) -> [QuickChatModel] {
        switch provider {
        case .fireworks: return [fireworksKimiK3]
        case .openAI: return [openAIGPT56Sol]
        case .openCode: return []
        }
    }

    static func defaultModelID(for provider: QuickChatProvider) -> String {
        models(for: provider).first?.id ?? ""
    }

    static func reasoningEfforts(
        for provider: QuickChatProvider,
        modelID: String
    ) -> [QuickChatReasoningEffort] {
        switch (provider, modelID) {
        case (.fireworks, fireworksKimiK3.id):
            // Preserve the Kimi K3 effort levels proven in testing-chat.
            return [.max, .high, .low]
        case (.openAI, openAIGPT56Sol.id):
            return [.max, .xhigh, .high, .medium, .low, .none]
        case (.openAI, let modelID) where modelID.lowercased().contains("gpt-5.6"):
            return [.max, .xhigh, .high, .medium, .low, .none]
        case (.openAI, let modelID) where isOpenAIReasoningModel(modelID):
            return modelID.lowercased().contains("-pro")
                ? [.high]
                : [.high, .medium, .low]
        case (.openCode, _):
            return [.automatic]
        default:
            // Provider discovery does not expose reasoning capability metadata.
            // Omitting the parameter is safe for otherwise compatible models.
            return [.none]
        }
    }

    static func defaultReasoningEffort(
        for provider: QuickChatProvider,
        modelID: String
    ) -> QuickChatReasoningEffort {
        let preferred: QuickChatReasoningEffort
        switch provider {
        case .fireworks: preferred = .max
        case .openAI: preferred = .medium
        case .openCode: preferred = .automatic
        }
        let supported = reasoningEfforts(for: provider, modelID: modelID)
        return supported.contains(preferred) ? preferred : supported[0]
    }

    static func validatedModelID(
        _ candidate: String?,
        for provider: QuickChatProvider
    ) -> String {
        guard let candidate,
              models(for: provider).contains(where: { $0.id == candidate }) else {
            return defaultModelID(for: provider)
        }
        return candidate
    }

    static func validatedReasoningEffort(
        _ candidate: QuickChatReasoningEffort?,
        for provider: QuickChatProvider,
        modelID: String
    ) -> QuickChatReasoningEffort {
        guard let candidate,
              reasoningEfforts(for: provider, modelID: modelID).contains(candidate) else {
            return defaultReasoningEffort(for: provider, modelID: modelID)
        }
        return candidate
    }

    private static func isOpenAIReasoningModel(_ modelID: String) -> Bool {
        let value = modelID.lowercased()
        guard !value.hasPrefix("ft:"), !value.contains("-chat") else {
            return false
        }
        if value.hasPrefix("gpt-5") { return true }
        guard value.first == "o",
              let series = value.dropFirst().first,
              series.isNumber else {
            return false
        }
        let suffix = value.dropFirst(2)
        return suffix.isEmpty || suffix.first == "-" || suffix.first == "."
    }
}

nonisolated struct QuickChatConfiguration: Sendable {
    let provider: QuickChatProvider
    let apiKey: String
    let modelID: String
    let reasoningEffort: QuickChatReasoningEffort
    let reasoningVariant: String?
    let supportsReasoningEffort: Bool
    let supportsAttachments: Bool
    let supportsTools: Bool
    let systemPrompt: String
    let searchTool: QuickChatSearchConfiguration?
    var isDateTimeToolEnabled = false

    var hasTools: Bool { searchTool != nil || isDateTimeToolEnabled }
}
