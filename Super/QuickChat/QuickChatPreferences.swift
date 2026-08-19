import Combine
import Foundation

@MainActor
final class QuickChatPreferences: ObservableObject {
    static let shared = QuickChatPreferences()
    static let defaultSystemPrompt = """
    You are a helpful chat assistant. Answer the user's request directly and conversationally. Use Markdown when helpful.
    """
    static let defaultSearchToolPrompt = """
    Use live web search when the user's question depends on current, uncertain, niche, or externally verifiable information. Use fewer searches, or none, when searching would not improve the answer. Read selected source pages when search excerpts do not provide enough evidence. In the final answer, distinguish sourced facts from inference and include the most useful source URLs.
    """

    @Published var provider: QuickChatProvider {
        didSet {
            defaults.set(provider.rawValue, forKey: PreferenceKey.provider)
            if provider == .openCode {
                refreshOpenCodeModels()
            } else {
                stopOpenCode()
            }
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
    @Published private(set) var openCodeModelID: String {
        didSet { defaults.set(openCodeModelID, forKey: PreferenceKey.openCodeModel) }
    }

    @Published private(set) var openCodeModels: [QuickChatModel] = []
    @Published private(set) var isLoadingOpenCodeModels = false
    @Published private(set) var openCodeModelsError: String?
    @Published private(set) var openCodeConnectedProviderCount = 0

    @Published var newChatTimeoutSeconds: Int {
        didSet {
            if newChatTimeoutSeconds < 1 {
                newChatTimeoutSeconds = 1
            }
            defaults.set(newChatTimeoutSeconds, forKey: PreferenceKey.newChatTimeoutSeconds)
        }
    }

    @Published var automaticallyCollapsesAgentWork: Bool {
        didSet {
            defaults.set(
                automaticallyCollapsesAgentWork,
                forKey: PreferenceKey.automaticallyCollapsesAgentWork
            )
        }
    }

    @Published var alwaysCollapsesAgentWork: Bool {
        didSet {
            defaults.set(
                alwaysCollapsesAgentWork,
                forKey: PreferenceKey.alwaysCollapsesAgentWork
            )
        }
    }

    @Published var systemPrompt: String {
        didSet { defaults.set(systemPrompt, forKey: PreferenceKey.systemPrompt) }
    }
    @Published var searchToolPrompt: String {
        didSet { defaults.set(searchToolPrompt, forKey: PreferenceKey.searchToolPrompt) }
    }

    @Published var isSearchToolEnabled: Bool {
        didSet {
            defaults.set(isSearchToolEnabled, forKey: PreferenceKey.searchToolEnabled)
            updateOpenCodeSearchAPIKey()
        }
    }
    @Published var searchProvider: QuickChatSearchProvider {
        didSet { defaults.set(searchProvider.rawValue, forKey: PreferenceKey.searchProvider) }
    }
    @Published private(set) var firecrawlAPIKey: String {
        didSet {
            keyStore.setAPIKey(firecrawlAPIKey, for: .firecrawl)
            updateOpenCodeSearchAPIKey()
        }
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
    @Published private(set) var openCodeReasoningEffort: QuickChatReasoningEffort {
        didSet {
            defaults.set(
                openCodeReasoningEffort.rawValue,
                forKey: PreferenceKey.openCodeReasoningEffort
            )
        }
    }

    private let defaults: UserDefaults
    private let keyStore: QuickChatKeyStore
    private var openCodeModelsTask: Task<Void, Never>?
    private var openCodeModelsGeneration = 0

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
        openCodeModelID = defaults.string(forKey: PreferenceKey.openCodeModel) ?? ""
        newChatTimeoutSeconds = max(
            1,
            (defaults.object(forKey: PreferenceKey.newChatTimeoutSeconds) as? NSNumber)?.intValue
                ?? 1800
        )
        automaticallyCollapsesAgentWork = defaults.object(
            forKey: PreferenceKey.automaticallyCollapsesAgentWork
        ) == nil || defaults.bool(forKey: PreferenceKey.automaticallyCollapsesAgentWork)
        alwaysCollapsesAgentWork = defaults.object(
            forKey: PreferenceKey.alwaysCollapsesAgentWork
        ) == nil || defaults.bool(forKey: PreferenceKey.alwaysCollapsesAgentWork)
        systemPrompt = defaults.string(forKey: PreferenceKey.systemPrompt)
            ?? Self.defaultSystemPrompt
        searchToolPrompt = defaults.string(forKey: PreferenceKey.searchToolPrompt)
            ?? Self.defaultSearchToolPrompt
        isSearchToolEnabled = defaults.bool(forKey: PreferenceKey.searchToolEnabled)
        searchProvider = QuickChatSearchProvider(
            rawValue: defaults.string(forKey: PreferenceKey.searchProvider) ?? ""
        ) ?? .firecrawl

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
        openCodeReasoningEffort = defaults
            .string(forKey: PreferenceKey.openCodeReasoningEffort)
            .flatMap(QuickChatReasoningEffort.init(rawValue:)) ?? .automatic

        fireworksAPIKey = keyStore.apiKey(for: .fireworks)
        openAIAPIKey = keyStore.apiKey(for: .openAI)
        firecrawlAPIKey = keyStore.apiKey(for: .firecrawl)
        updateOpenCodeSearchAPIKey()

        if provider == .openCode {
            refreshOpenCodeModels()
        }
    }

    var modelsForCurrentProvider: [QuickChatModel] {
        switch provider {
        case .fireworks, .openAI:
            return QuickChatProviderCatalog.models(for: provider)
        case .openCode:
            return openCodeModels
        }
    }

    var currentModelID: String {
        modelID(for: provider)
    }

    var currentDefaultReasoningEffort: QuickChatReasoningEffort {
        validatedReasoningEffort(
            reasoningEffort(for: provider),
            for: provider,
            modelID: currentModelID
        )
    }

    var currentSupportedReasoningEfforts: [QuickChatReasoningEffort] {
        supportedReasoningEfforts(for: provider, modelID: currentModelID)
    }

    var openCodeStatusText: String {
        if isLoadingOpenCodeModels {
            return "Starting the local server and loading authenticated models..."
        }
        if let openCodeModelsError {
            return openCodeModelsError
        }
        guard !openCodeModels.isEmpty else {
            return "No authenticated OpenCode models loaded."
        }
        let providerLabel = openCodeConnectedProviderCount == 1 ? "provider" : "providers"
        return "\(openCodeModels.count) models from \(openCodeConnectedProviderCount) connected \(providerLabel)."
    }

    func apiKey(for provider: QuickChatProvider) -> String {
        switch provider {
        case .fireworks: return fireworksAPIKey
        case .openAI: return openAIAPIKey
        case .openCode: return ""
        }
    }

    func setAPIKey(_ key: String, for provider: QuickChatProvider) {
        switch provider {
        case .fireworks: fireworksAPIKey = key
        case .openAI: openAIAPIKey = key
        case .openCode: break
        }
    }

    func searchAPIKey(for provider: QuickChatSearchProvider) -> String {
        switch provider {
        case .firecrawl: return firecrawlAPIKey
        }
    }

    func setSearchAPIKey(_ key: String, for provider: QuickChatSearchProvider) {
        switch provider {
        case .firecrawl: firecrawlAPIKey = key
        }
    }

    private func updateOpenCodeSearchAPIKey() {
        OpenCodeServerManager.shared.updateSearchAPIKey(
            isSearchToolEnabled ? firecrawlAPIKey : ""
        )
    }

    func modelID(for provider: QuickChatProvider) -> String {
        switch provider {
        case .fireworks: return fireworksModelID
        case .openAI: return openAIModelID
        case .openCode: return openCodeModelID
        }
    }

    func setModelID(_ modelID: String, for provider: QuickChatProvider) {
        switch provider {
        case .fireworks:
            let validated = QuickChatProviderCatalog.validatedModelID(modelID, for: provider)
            fireworksModelID = validated
            fireworksReasoningEffort = QuickChatProviderCatalog.validatedReasoningEffort(
                fireworksReasoningEffort,
                for: provider,
                modelID: validated
            )
        case .openAI:
            let validated = QuickChatProviderCatalog.validatedModelID(modelID, for: provider)
            openAIModelID = validated
            openAIReasoningEffort = QuickChatProviderCatalog.validatedReasoningEffort(
                openAIReasoningEffort,
                for: provider,
                modelID: validated
            )
        case .openCode:
            guard openCodeModels.contains(where: { $0.id == modelID }) else { return }
            openCodeModelID = modelID
            openCodeReasoningEffort = validatedReasoningEffort(
                openCodeReasoningEffort,
                for: provider,
                modelID: modelID
            )
        }
    }

    func reasoningEffort(for provider: QuickChatProvider) -> QuickChatReasoningEffort {
        switch provider {
        case .fireworks: return fireworksReasoningEffort
        case .openAI: return openAIReasoningEffort
        case .openCode: return openCodeReasoningEffort
        }
    }

    func setReasoningEffort(
        _ effort: QuickChatReasoningEffort,
        for provider: QuickChatProvider
    ) {
        let modelID = modelID(for: provider)
        let validated = validatedReasoningEffort(
            effort,
            for: provider,
            modelID: modelID
        )
        switch provider {
        case .fireworks: fireworksReasoningEffort = validated
        case .openAI: openAIReasoningEffort = validated
        case .openCode: openCodeReasoningEffort = validated
        }
    }

    func refreshOpenCodeModels(restartServer: Bool = false) {
        if !restartServer, openCodeModelsTask != nil {
            return
        }
        openCodeModelsGeneration &+= 1
        let generation = openCodeModelsGeneration
        let previousTask = openCodeModelsTask
        openCodeModelsTask?.cancel()
        openCodeModelsTask = Task { [weak self] in
            await previousTask?.value
            guard !Task.isCancelled else { return }
            await self?.loadOpenCodeModels(
                restartServer: restartServer,
                generation: generation
            )
        }
    }

    func stopOpenCode() {
        openCodeModelsGeneration &+= 1
        openCodeModelsTask?.cancel()
        openCodeModelsTask = nil
        isLoadingOpenCodeModels = false
        OpenCodeServerManager.shared.stop()
    }

    private func loadOpenCodeModels(
        restartServer: Bool,
        generation: Int
    ) async {
        guard generation == openCodeModelsGeneration else { return }
        isLoadingOpenCodeModels = true
        openCodeModelsError = nil
        defer {
            if generation == openCodeModelsGeneration {
                isLoadingOpenCodeModels = false
                openCodeModelsTask = nil
            }
        }

        do {
            let catalog = try await OpenCodeClient.availableModels(
                restartServer: restartServer
            )
            try Task.checkCancellation()
            guard generation == openCodeModelsGeneration,
                  provider == .openCode else {
                throw CancellationError()
            }
            guard !catalog.models.isEmpty else {
                throw OpenCodeModelError(
                    message: "OpenCode has no connected providers with text-capable models."
                )
            }
            openCodeModels = catalog.models
            openCodeConnectedProviderCount = catalog.connectedProviderCount
            if !catalog.models.contains(where: { $0.id == openCodeModelID }) {
                openCodeModelID = catalog.defaultModelID ?? catalog.models[0].id
            }
            openCodeReasoningEffort = validatedReasoningEffort(
                openCodeReasoningEffort,
                for: .openCode,
                modelID: openCodeModelID
            )
        } catch is CancellationError {
            return
        } catch let error as OpenCodeServerManager.ActiveChatError {
            guard generation == openCodeModelsGeneration else { return }
            openCodeModelsError = error.localizedDescription
            return
        } catch {
            guard generation == openCodeModelsGeneration,
                  !Task.isCancelled,
                  provider == .openCode else { return }
            openCodeModels = []
            openCodeConnectedProviderCount = 0
            openCodeModelsError = error.localizedDescription
        }
    }

    func configuration(
        promptContext runtimePromptContext: QuickChatPromptRuntimeContext,
        reasoningEffortOverride: QuickChatReasoningEffort? = nil
    ) -> QuickChatConfiguration {
        let modelID = currentModelID
        let effort = validatedReasoningEffort(
            reasoningEffortOverride ?? currentDefaultReasoningEffort,
            for: provider,
            modelID: modelID
        )
        let selectedModel = modelsForCurrentProvider.first(where: { $0.id == modelID })
        let usableModelID = provider == .openCode && selectedModel == nil ? "" : modelID
        let fullUserName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let promptContext = QuickChatPromptTemplate.Context(
            date: Date(),
            provider: provider.displayName,
            model: selectedModel?.displayName ?? modelID,
            reasoningEffort: effort.title,
            searchProvider: isSearchToolEnabled ? searchProvider.displayName : "Disabled",
            runtime: runtimePromptContext,
            userName: fullUserName.isEmpty ? NSUserName() : fullUserName,
            computerName: Host.current().localizedName
                ?? ProcessInfo.processInfo.hostName
        )
        let reasoningVariant = provider == .openCode
            && effort != .automatic
            && selectedModel?.reasoningEfforts.contains(effort) == true
            ? effort.rawValue
            : nil
        return QuickChatConfiguration(
            provider: provider,
            apiKey: apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines),
            modelID: usableModelID,
            reasoningEffort: effort,
            reasoningVariant: reasoningVariant,
            supportsAttachments: selectedModel?.supportsAttachments ?? (provider != .openCode),
            systemPrompt: QuickChatPromptTemplate.resolve(
                systemPrompt,
                context: promptContext
            ),
            searchTool: isSearchToolEnabled
                ? QuickChatSearchConfiguration(
                    provider: searchProvider,
                    apiKey: searchAPIKey(for: searchProvider)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    prompt: QuickChatPromptTemplate.resolve(
                        searchToolPrompt,
                        context: promptContext
                    )
                )
                : nil
        )
    }

    private func supportedReasoningEfforts(
        for provider: QuickChatProvider,
        modelID: String
    ) -> [QuickChatReasoningEffort] {
        guard provider == .openCode else {
            return QuickChatProviderCatalog.reasoningEfforts(
                for: provider,
                modelID: modelID
            )
        }
        guard let model = openCodeModels.first(where: { $0.id == modelID }),
              !model.reasoningEfforts.isEmpty else {
            return [.automatic]
        }
        return model.reasoningEfforts
    }

    private func validatedReasoningEffort(
        _ candidate: QuickChatReasoningEffort?,
        for provider: QuickChatProvider,
        modelID: String
    ) -> QuickChatReasoningEffort {
        guard provider == .openCode else {
            return QuickChatProviderCatalog.validatedReasoningEffort(
                candidate,
                for: provider,
                modelID: modelID
            )
        }
        let supported = supportedReasoningEfforts(for: provider, modelID: modelID)
        if let candidate, supported.contains(candidate) {
            return candidate
        }
        return supported.contains(.automatic) ? .automatic : supported[0]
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
        static let openCodeModel = "super.quick-chat.opencode.model"
        static let fireworksReasoningEffort = "super.quick-chat.fireworks.reasoning-effort"
        static let openAIReasoningEffort = "super.quick-chat.openai.reasoning-effort"
        static let openCodeReasoningEffort = "super.quick-chat.opencode.reasoning-effort"
        static let newChatTimeoutSeconds = "super.quick-chat.new-chat-timeout-seconds"
        static let automaticallyCollapsesAgentWork =
            "super.quick-chat.automatically-collapses-agent-work"
        static let alwaysCollapsesAgentWork =
            "super.quick-chat.always-collapses-agent-work"
        static let systemPrompt = "super.quick-chat.system-prompt"
        static let searchToolPrompt = "super.quick-chat.search.prompt"
        static let searchToolEnabled = "super.quick-chat.search.enabled"
        static let searchProvider = "super.quick-chat.search.provider"
    }

    private struct OpenCodeModelError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
