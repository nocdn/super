import Combine
import Foundation

@MainActor
final class QuickChatPreferences: ObservableObject {
    static let shared = QuickChatPreferences()

    @Published var provider: QuickChatProvider {
        didSet {
            defaults.set(provider.rawValue, forKey: PreferenceKey.provider)
        }
    }

    @Published private(set) var fireworksAPIKey: String {
        didSet { keyStore.setAPIKey(fireworksAPIKey, for: .fireworks) }
    }
    @Published private(set) var openAIAPIKey: String {
        didSet { keyStore.setAPIKey(openAIAPIKey, for: .openAI) }
    }

    @Published private(set) var fireworksModelID: String {
        didSet { defaults.set(fireworksModelID, forKey: PreferenceKey.fireworksModel) }
    }
    @Published private(set) var openAIModelID: String {
        didSet { defaults.set(openAIModelID, forKey: PreferenceKey.openAIModel) }
    }

    @Published private(set) var fireworksReasoningEffort: QuickChatReasoningEffort {
        didSet {
            defaults.set(
                fireworksReasoningEffort.rawValue,
                forKey: PreferenceKey.fireworksReasoningEffort
            )
        }
    }
    @Published private(set) var openAIReasoningEffort: QuickChatReasoningEffort {
        didSet {
            defaults.set(
                openAIReasoningEffort.rawValue,
                forKey: PreferenceKey.openAIReasoningEffort
            )
        }
    }

    private let defaults: UserDefaults
    private let keyStore: QuickChatKeyStore

    private init() {
        let defaults = UserDefaults.standard
        let keyStore = QuickChatKeyStore.shared
        self.defaults = defaults
        self.keyStore = keyStore

        provider = QuickChatProvider(
            rawValue: defaults.string(forKey: PreferenceKey.provider) ?? ""
        ) ?? .fireworks

        let loadedFireworksModelID = QuickChatProviderCatalog.validatedModelID(
            defaults.string(forKey: PreferenceKey.fireworksModel),
            for: .fireworks
        )
        let loadedOpenAIModelID = QuickChatProviderCatalog.validatedModelID(
            defaults.string(forKey: PreferenceKey.openAIModel),
            for: .openAI
        )
        fireworksModelID = loadedFireworksModelID
        openAIModelID = loadedOpenAIModelID

        fireworksReasoningEffort = Self.loadReasoningEffort(
            defaults: defaults,
            key: PreferenceKey.fireworksReasoningEffort,
            provider: .fireworks,
            modelID: loadedFireworksModelID
        )
        openAIReasoningEffort = Self.loadReasoningEffort(
            defaults: defaults,
            key: PreferenceKey.openAIReasoningEffort,
            provider: .openAI,
            modelID: loadedOpenAIModelID
        )

        fireworksAPIKey = keyStore.apiKey(for: .fireworks)
        openAIAPIKey = keyStore.apiKey(for: .openAI)
    }

    var modelsForCurrentProvider: [QuickChatModel] {
        QuickChatProviderCatalog.models(for: provider)
    }

    var currentModelID: String {
        modelID(for: provider)
    }

    var currentDefaultReasoningEffort: QuickChatReasoningEffort {
        reasoningEffort(for: provider)
    }

    var currentSupportedReasoningEfforts: [QuickChatReasoningEffort] {
        QuickChatProviderCatalog.reasoningEfforts(
            for: provider,
            modelID: currentModelID
        )
    }

    func apiKey(for provider: QuickChatProvider) -> String {
        switch provider {
        case .fireworks: return fireworksAPIKey
        case .openAI: return openAIAPIKey
        }
    }

    func setAPIKey(_ key: String, for provider: QuickChatProvider) {
        switch provider {
        case .fireworks: fireworksAPIKey = key
        case .openAI: openAIAPIKey = key
        }
    }

    func modelID(for provider: QuickChatProvider) -> String {
        switch provider {
        case .fireworks: return fireworksModelID
        case .openAI: return openAIModelID
        }
    }

    func setModelID(_ modelID: String, for provider: QuickChatProvider) {
        let validated = QuickChatProviderCatalog.validatedModelID(modelID, for: provider)
        switch provider {
        case .fireworks:
            fireworksModelID = validated
            fireworksReasoningEffort = QuickChatProviderCatalog.validatedReasoningEffort(
                fireworksReasoningEffort,
                for: provider,
                modelID: validated
            )
        case .openAI:
            openAIModelID = validated
            openAIReasoningEffort = QuickChatProviderCatalog.validatedReasoningEffort(
                openAIReasoningEffort,
                for: provider,
                modelID: validated
            )
        }
    }

    func reasoningEffort(for provider: QuickChatProvider) -> QuickChatReasoningEffort {
        switch provider {
        case .fireworks: return fireworksReasoningEffort
        case .openAI: return openAIReasoningEffort
        }
    }

    func setReasoningEffort(
        _ effort: QuickChatReasoningEffort,
        for provider: QuickChatProvider
    ) {
        let modelID = modelID(for: provider)
        let validated = QuickChatProviderCatalog.validatedReasoningEffort(
            effort,
            for: provider,
            modelID: modelID
        )
        switch provider {
        case .fireworks: fireworksReasoningEffort = validated
        case .openAI: openAIReasoningEffort = validated
        }
    }

    func configuration(
        reasoningEffortOverride: QuickChatReasoningEffort? = nil
    ) -> QuickChatConfiguration {
        let modelID = currentModelID
        let effort = QuickChatProviderCatalog.validatedReasoningEffort(
            reasoningEffortOverride ?? currentDefaultReasoningEffort,
            for: provider,
            modelID: modelID
        )
        return QuickChatConfiguration(
            provider: provider,
            apiKey: apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines),
            modelID: modelID,
            reasoningEffort: effort
        )
    }

    private static func loadReasoningEffort(
        defaults: UserDefaults,
        key: String,
        provider: QuickChatProvider,
        modelID: String
    ) -> QuickChatReasoningEffort {
        let stored = defaults.string(forKey: key).flatMap(QuickChatReasoningEffort.init(rawValue:))
        return QuickChatProviderCatalog.validatedReasoningEffort(
            stored,
            for: provider,
            modelID: modelID
        )
    }

    private enum PreferenceKey {
        static let provider = "super.quick-chat.provider"
        static let fireworksModel = "super.quick-chat.fireworks.model"
        static let openAIModel = "super.quick-chat.openai.model"
        static let fireworksReasoningEffort = "super.quick-chat.fireworks.reasoning-effort"
        static let openAIReasoningEffort = "super.quick-chat.openai.reasoning-effort"
    }
}
