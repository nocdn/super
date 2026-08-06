import Foundation

nonisolated enum QuickChatProvider: String, CaseIterable, Identifiable, Codable, Sendable {
    case fireworks
    case openAI = "openai"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fireworks: return "Fireworks"
        case .openAI: return "OpenAI"
        }
    }

    var apiKeyTitle: String {
        "\(displayName) API Key"
    }
}

nonisolated struct QuickChatModel: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
}

nonisolated enum QuickChatReasoningEffort: String, CaseIterable, Identifiable, Codable, Sendable {
    case max
    case xhigh
    case high
    case medium
    case low
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .max: return "Max"
        case .xhigh: return "XHigh"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .none: return "None"
        }
    }
}

/// The single catalog for provider labels, model slugs, defaults, and capabilities.
/// Settings and request construction both resolve through this catalog so they cannot drift.
nonisolated enum QuickChatProviderCatalog {
    static let fireworksKimiK3 = QuickChatModel(
        id: "accounts/fireworks/models/kimi-k3",
        displayName: "Kimi K3"
    )
    static let openAIGPT56Sol = QuickChatModel(
        id: "gpt-5.6-sol",
        displayName: "GPT-5.6 Sol"
    )

    static func models(for provider: QuickChatProvider) -> [QuickChatModel] {
        switch provider {
        case .fireworks: return [fireworksKimiK3]
        case .openAI: return [openAIGPT56Sol]
        }
    }

    static func defaultModelID(for provider: QuickChatProvider) -> String {
        models(for: provider)[0].id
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
        default:
            return reasoningEfforts(
                for: provider,
                modelID: defaultModelID(for: provider)
            )
        }
    }

    static func defaultReasoningEffort(
        for provider: QuickChatProvider,
        modelID: String
    ) -> QuickChatReasoningEffort {
        switch provider {
        case .fireworks: return .max
        case .openAI: return .medium
        }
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
}

nonisolated struct QuickChatConfiguration: Sendable {
    let provider: QuickChatProvider
    let apiKey: String
    let modelID: String
    let reasoningEffort: QuickChatReasoningEffort
}
