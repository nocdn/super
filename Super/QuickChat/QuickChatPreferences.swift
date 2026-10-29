import Combine
import Foundation

nonisolated enum QuickChatWindowDimension: String, CaseIterable, Identifiable, Sendable {
    case small
    case medium
    case large

    var id: Self { self }

    var title: String {
        rawValue.capitalized
    }

    var width: CGFloat {
        switch self {
        case .small: 600
        case .medium: 720
        case .large: 840
        }
    }

    var height: CGFloat {
        switch self {
        case .small: 480
        case .medium: 600
        case .large: 640
        }
    }
}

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
                refreshModels(for: provider)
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
    @Published private(set) var fireworksModels: [QuickChatModel] = []
    @Published private(set) var openAIModels: [QuickChatModel] = []
    @Published private(set) var isLoadingFireworksModels = false
    @Published private(set) var isLoadingOpenAIModels = false
    @Published private(set) var fireworksModelsError: String?
    @Published private(set) var openAIModelsError: String?

    @Published var newChatTimeoutSeconds: Int {
        didSet {
            if newChatTimeoutSeconds < 1 {
                newChatTimeoutSeconds = 1
            }
            defaults.set(newChatTimeoutSeconds, forKey: PreferenceKey.newChatTimeoutSeconds)
        }
    }

    @Published var windowWidth: QuickChatWindowDimension {
        didSet { defaults.set(windowWidth.rawValue, forKey: PreferenceKey.windowWidth) }
    }

    @Published var windowHeight: QuickChatWindowDimension {
        didSet { defaults.set(windowHeight.rawValue, forKey: PreferenceKey.windowHeight) }
    }

    var windowSize: CGSize {
        CGSize(width: windowWidth.width, height: windowHeight.height)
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

    @Published var isDebugModeEnabled: Bool {
        didSet { defaults.set(isDebugModeEnabled, forKey: PreferenceKey.debugModeEnabled) }
    }

    @Published var alwaysKeepsWindowOpen: Bool {
        didSet { defaults.set(alwaysKeepsWindowOpen, forKey: PreferenceKey.alwaysKeepsWindowOpen) }
    }

    var keepsWindowOpenForDebugging: Bool {
        isDebugModeEnabled && alwaysKeepsWindowOpen
    }

    @Published var systemPrompt: String {
        didSet { defaults.set(systemPrompt, forKey: PreferenceKey.systemPrompt) }
    }
    @Published var searchToolPrompt: String {
        didSet { defaults.set(searchToolPrompt, forKey: PreferenceKey.searchToolPrompt) }
    }

    @Published var isDateTimeToolEnabled: Bool {
        didSet { defaults.set(isDateTimeToolEnabled, forKey: PreferenceKey.dateTimeToolEnabled) }
    }

    @Published var isSearchToolEnabled: Bool {
        didSet {
            defaults.set(isSearchToolEnabled, forKey: PreferenceKey.searchToolEnabled)
            updateOpenCodeSearchConfiguration()
        }
    }
    @Published var searchProvider: QuickChatSearchProvider {
        didSet {
            defaults.set(searchProvider.rawValue, forKey: PreferenceKey.searchProvider)
            updateOpenCodeSearchConfiguration()
        }
    }
    @Published private(set) var firecrawlAPIKey: String {
        didSet {
            keyStore.setAPIKey(firecrawlAPIKey, for: .firecrawl)
            updateOpenCodeSearchConfiguration()
        }
    }
    @Published private(set) var parallelAPIKey: String {
        didSet {
            keyStore.setAPIKey(parallelAPIKey, for: .parallel)
            updateOpenCodeSearchConfiguration()
        }
    }
    @Published var parallelSearchMode: QuickChatParallelSearchMode {
        didSet {
            defaults.set(parallelSearchMode.rawValue, forKey: PreferenceKey.parallelSearchMode)
            updateOpenCodeSearchConfiguration()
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
    private var modelDiscoveryTasks: [QuickChatProvider: Task<Void, Never>] = [:]
    private var modelDiscoveryGenerations: [QuickChatProvider: Int] = [:]

    private init() {
        let defaults = UserDefaults.standard
        let keyStore = QuickChatKeyStore.shared
        self.defaults = defaults
        self.keyStore = keyStore

        provider = QuickChatProvider(
            rawValue: defaults.string(forKey: PreferenceKey.provider) ?? ""
        ) ?? .fireworks

        let loadedFireworksModelID = Self.storedModelID(
            defaults.string(forKey: PreferenceKey.fireworksModel),
            provider: .fireworks
        )
        let loadedOpenAIModelID = Self.storedModelID(
            defaults.string(forKey: PreferenceKey.openAIModel),
            provider: .openAI
        )
        fireworksModelID = loadedFireworksModelID
        openAIModelID = loadedOpenAIModelID
        openCodeModelID = defaults.string(forKey: PreferenceKey.openCodeModel) ?? ""
        fireworksModels = Self.initialModels(
            provider: .fireworks,
            storedModelID: loadedFireworksModelID
        )
        openAIModels = Self.initialModels(
            provider: .openAI,
            storedModelID: loadedOpenAIModelID
        )
        newChatTimeoutSeconds = max(
            1,
            (defaults.object(forKey: PreferenceKey.newChatTimeoutSeconds) as? NSNumber)?.intValue
                ?? 1800
        )
        windowWidth = QuickChatWindowDimension(
            rawValue: defaults.string(forKey: PreferenceKey.windowWidth) ?? ""
        ) ?? .medium
        windowHeight = QuickChatWindowDimension(
            rawValue: defaults.string(forKey: PreferenceKey.windowHeight) ?? ""
        ) ?? .small
        automaticallyCollapsesAgentWork = defaults.object(
            forKey: PreferenceKey.automaticallyCollapsesAgentWork
        ) == nil || defaults.bool(forKey: PreferenceKey.automaticallyCollapsesAgentWork)
        alwaysCollapsesAgentWork = defaults.object(
            forKey: PreferenceKey.alwaysCollapsesAgentWork
        ) == nil || defaults.bool(forKey: PreferenceKey.alwaysCollapsesAgentWork)
        isDebugModeEnabled = defaults.bool(forKey: PreferenceKey.debugModeEnabled)
        alwaysKeepsWindowOpen = defaults.bool(forKey: PreferenceKey.alwaysKeepsWindowOpen)
        systemPrompt = defaults.string(forKey: PreferenceKey.systemPrompt)
            ?? Self.defaultSystemPrompt
        searchToolPrompt = defaults.string(forKey: PreferenceKey.searchToolPrompt)
            ?? Self.defaultSearchToolPrompt
        isSearchToolEnabled = defaults.bool(forKey: PreferenceKey.searchToolEnabled)
        isDateTimeToolEnabled = defaults.bool(forKey: PreferenceKey.dateTimeToolEnabled)
        searchProvider = QuickChatSearchProvider(
            rawValue: defaults.string(forKey: PreferenceKey.searchProvider) ?? ""
        ) ?? .firecrawl
        parallelSearchMode = QuickChatParallelSearchMode(
            rawValue: defaults.string(forKey: PreferenceKey.parallelSearchMode) ?? ""
        ) ?? .fast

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
        parallelAPIKey = keyStore.apiKey(for: .parallel)
        updateOpenCodeSearchConfiguration()

        if provider == .openCode {
            refreshOpenCodeModels()
        } else {
            refreshModels(for: provider)
        }
    }

    var modelsForCurrentProvider: [QuickChatModel] {
        switch provider {
        case .fireworks:
            return fireworksModels
        case .openAI:
            return openAIModels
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

    func modelStatusText(for provider: QuickChatProvider) -> String {
        let models = models(for: provider)
        if isLoadingModels(for: provider) {
            let modelLabel = models.count == 1 ? "model" : "models"
            return "Loading from \(provider.displayName)... \(models.count) \(modelLabel) currently available."
        }
        if let error = modelsError(for: provider) {
            let modelLabel = models.count == 1 ? "model remains" : "models remain"
            return "\(error) \(models.count) \(modelLabel) available."
        }
        guard !apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let modelLabel = models.count == 1 ? "fallback model" : "fallback models"
            return "Add an API key to refresh. \(models.count) \(modelLabel) available."
        }
        let modelLabel = models.count == 1 ? "model" : "models"
        return "\(models.count) \(modelLabel) available."
    }

    func isLoadingModels(for provider: QuickChatProvider) -> Bool {
        switch provider {
        case .fireworks: return isLoadingFireworksModels
        case .openAI: return isLoadingOpenAIModels
        case .openCode: return isLoadingOpenCodeModels
        }
    }

    func canRefreshModels(for provider: QuickChatProvider) -> Bool {
        provider != .openCode
            && !isLoadingModels(for: provider)
            && !apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        case .fireworks:
            guard fireworksAPIKey != key else { return }
            fireworksAPIKey = key
            cancelModelDiscovery(for: provider)
            resetModelsAfterCredentialChange(for: provider)
        case .openAI:
            guard openAIAPIKey != key else { return }
            openAIAPIKey = key
            cancelModelDiscovery(for: provider)
            resetModelsAfterCredentialChange(for: provider)
        case .openCode: break
        }
    }

    func searchAPIKey(for provider: QuickChatSearchProvider) -> String {
        switch provider {
        case .firecrawl: return firecrawlAPIKey
        case .parallel: return parallelAPIKey
        }
    }

    func setSearchAPIKey(_ key: String, for provider: QuickChatSearchProvider) {
        switch provider {
        case .firecrawl: firecrawlAPIKey = key
        case .parallel: parallelAPIKey = key
        }
    }

    private func updateOpenCodeSearchConfiguration() {
        OpenCodeServerManager.shared.updateSearchConfiguration(
            isSearchToolEnabled
                ? QuickChatSearchConfiguration(
                    provider: searchProvider,
                    apiKey: searchAPIKey(for: searchProvider)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    prompt: "",
                    parallelMode: parallelSearchMode
                )
                : nil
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
            guard fireworksModels.contains(where: { $0.id == modelID }) else { return }
            fireworksModelID = modelID
            fireworksReasoningEffort = validatedReasoningEffort(
                fireworksReasoningEffort,
                for: provider,
                modelID: modelID
            )
        case .openAI:
            guard openAIModels.contains(where: { $0.id == modelID }) else { return }
            openAIModelID = modelID
            openAIReasoningEffort = validatedReasoningEffort(
                openAIReasoningEffort,
                for: provider,
                modelID: modelID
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

    func refreshModels(for provider: QuickChatProvider) {
        guard provider == .fireworks || provider == .openAI,
              modelDiscoveryTasks[provider] == nil else {
            return
        }
        let apiKey = apiKey(for: provider)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else { return }

        let generation = (modelDiscoveryGenerations[provider] ?? 0) &+ 1
        modelDiscoveryGenerations[provider] = generation
        setModelsLoading(true, for: provider)
        setModelsError(nil, for: provider)
        modelDiscoveryTasks[provider] = Task { [weak self] in
            guard let self else { return }
            await self.loadModels(
                for: provider,
                apiKey: apiKey,
                generation: generation
            )
        }
    }

    private func loadModels(
        for provider: QuickChatProvider,
        apiKey: String,
        generation: Int
    ) async {
        defer {
            if modelDiscoveryGenerations[provider] == generation {
                setModelsLoading(false, for: provider)
                modelDiscoveryTasks[provider] = nil
            }
        }

        do {
            let discovered = try await QuickChatModelDiscoveryClient.availableModels(
                for: provider,
                apiKey: apiKey
            )
            try Task.checkCancellation()
            guard modelDiscoveryGenerations[provider] == generation,
                  self.apiKey(for: provider)
                    .trimmingCharacters(in: .whitespacesAndNewlines) == apiKey else {
                throw CancellationError()
            }
            guard !discovered.isEmpty else {
                throw QuickChatModelDiscoveryClient.DiscoveryError(
                    message: "\(provider.displayName) returned no compatible chat models."
                )
            }

            let updatedModels = discovered
            setModels(updatedModels, for: provider)
            let currentID = modelID(for: provider)
            if !updatedModels.contains(where: { $0.id == currentID }) {
                let preferredID = QuickChatProviderCatalog.defaultModelID(for: provider)
                let replacementID = updatedModels.contains(where: { $0.id == preferredID })
                    ? preferredID
                    : updatedModels[0].id
                setModelID(replacementID, for: provider)
            } else {
                setReasoningEffort(reasoningEffort(for: provider), for: provider)
            }
        } catch is CancellationError {
            return
        } catch {
            guard modelDiscoveryGenerations[provider] == generation,
                  !Task.isCancelled else {
                return
            }
            setModelsError(error.localizedDescription, for: provider)
        }
    }

    private func cancelModelDiscovery(for provider: QuickChatProvider) {
        modelDiscoveryGenerations[provider] = (modelDiscoveryGenerations[provider] ?? 0) &+ 1
        modelDiscoveryTasks.removeValue(forKey: provider)?.cancel()
        setModelsLoading(false, for: provider)
        setModelsError(nil, for: provider)
    }

    private func resetModelsAfterCredentialChange(for provider: QuickChatProvider) {
        let fallbackModels = QuickChatProviderCatalog.models(for: provider)
        setModels(fallbackModels, for: provider)
        if let fallbackID = fallbackModels.first?.id {
            setModelID(fallbackID, for: provider)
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
            HotkeyLogger.log("OpenCode models unavailable: \(error.localizedDescription)")
        }
    }

    func configuration(
        promptContext runtimePromptContext: QuickChatPromptRuntimeContext,
        reasoningEffortOverride: QuickChatReasoningEffort? = nil,
        allowsWebSearch: Bool
    ) -> QuickChatConfiguration {
        let modelID = currentModelID
        let effort = validatedReasoningEffort(
            reasoningEffortOverride ?? currentDefaultReasoningEffort,
            for: provider,
            modelID: modelID
        )
        let selectedModel = modelsForCurrentProvider.first(where: { $0.id == modelID })
        let usableModelID = provider == .openCode && selectedModel == nil ? "" : modelID
        let includesSearchTool = allowsWebSearch && isSearchToolEnabled
        let fullUserName = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let promptContext = QuickChatPromptTemplate.Context(
            date: Date(),
            provider: provider.displayName,
            model: selectedModel?.displayName ?? modelID,
            reasoningEffort: effort.title,
            searchProvider: includesSearchTool ? searchProvider.displayName : "Disabled",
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
            supportsReasoningEffort: selectedModel?.reasoningEfforts.contains(where: {
                $0 != .none && $0 != .automatic
            }) == true,
            supportsAttachments: selectedModel?.supportsAttachments ?? false,
            supportsTools: selectedModel?.supportsTools ?? false,
            systemPrompt: QuickChatPromptTemplate.resolve(
                systemPrompt,
                context: promptContext
            ),
            searchTool: includesSearchTool
                ? QuickChatSearchConfiguration(
                    provider: searchProvider,
                    apiKey: searchAPIKey(for: searchProvider)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    prompt: QuickChatPromptTemplate.resolve(
                        searchToolPrompt,
                        context: promptContext
                    ),
                    parallelMode: parallelSearchMode
                )
                : nil,
            isDateTimeToolEnabled: isDateTimeToolEnabled
        )
    }

    private func supportedReasoningEfforts(
        for provider: QuickChatProvider,
        modelID: String
    ) -> [QuickChatReasoningEffort] {
        if let model = models(for: provider).first(where: { $0.id == modelID }),
           !model.reasoningEfforts.isEmpty {
            return model.reasoningEfforts
        }
        return provider == .openCode
            ? [.automatic]
            : QuickChatProviderCatalog.reasoningEfforts(for: provider, modelID: modelID)
    }

    private func validatedReasoningEffort(
        _ candidate: QuickChatReasoningEffort?,
        for provider: QuickChatProvider,
        modelID: String
    ) -> QuickChatReasoningEffort {
        let supported = supportedReasoningEfforts(for: provider, modelID: modelID)
        if let candidate, supported.contains(candidate) {
            return candidate
        }
        let preferred = QuickChatProviderCatalog.defaultReasoningEffort(
            for: provider,
            modelID: modelID
        )
        return supported.contains(preferred) ? preferred : supported[0]
    }

    private func models(for provider: QuickChatProvider) -> [QuickChatModel] {
        switch provider {
        case .fireworks: return fireworksModels
        case .openAI: return openAIModels
        case .openCode: return openCodeModels
        }
    }

    private func modelsError(for provider: QuickChatProvider) -> String? {
        switch provider {
        case .fireworks: return fireworksModelsError
        case .openAI: return openAIModelsError
        case .openCode: return openCodeModelsError
        }
    }

    private func setModels(_ models: [QuickChatModel], for provider: QuickChatProvider) {
        switch provider {
        case .fireworks: fireworksModels = models
        case .openAI: openAIModels = models
        case .openCode: openCodeModels = models
        }
    }

    private func setModelsLoading(_ isLoading: Bool, for provider: QuickChatProvider) {
        switch provider {
        case .fireworks: isLoadingFireworksModels = isLoading
        case .openAI: isLoadingOpenAIModels = isLoading
        case .openCode: isLoadingOpenCodeModels = isLoading
        }
    }

    private func setModelsError(_ error: String?, for provider: QuickChatProvider) {
        switch provider {
        case .fireworks: fireworksModelsError = error
        case .openAI: openAIModelsError = error
        case .openCode: openCodeModelsError = error
        }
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

    private static func storedModelID(
        _ candidate: String?,
        provider: QuickChatProvider
    ) -> String {
        let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !candidate.isEmpty else {
            return QuickChatProviderCatalog.defaultModelID(for: provider)
        }
        if provider == .openAI,
           QuickChatModelDiscoveryClient.provisionalModel(
               for: provider,
               modelID: candidate
           ) == nil {
            return QuickChatProviderCatalog.defaultModelID(for: provider)
        }
        return candidate
    }

    private static func initialModels(
        provider: QuickChatProvider,
        storedModelID: String
    ) -> [QuickChatModel] {
        var models = QuickChatProviderCatalog.models(for: provider)
        if !storedModelID.isEmpty,
           !models.contains(where: { $0.id == storedModelID }),
           let provisionalModel = QuickChatModelDiscoveryClient.provisionalModel(
               for: provider,
               modelID: storedModelID
           ) {
            models.append(provisionalModel)
        }
        return models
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
        static let windowWidth = "super.quick-chat.window.width"
        static let windowHeight = "super.quick-chat.window.height"
        static let automaticallyCollapsesAgentWork =
            "super.quick-chat.automatically-collapses-agent-work"
        static let alwaysCollapsesAgentWork =
            "super.quick-chat.always-collapses-agent-work"
        static let debugModeEnabled = "super.quick-chat.debug.enabled"
        static let alwaysKeepsWindowOpen = "super.quick-chat.debug.always-keeps-window-open"
        static let systemPrompt = "super.quick-chat.system-prompt"
        static let searchToolPrompt = "super.quick-chat.search.prompt"
        static let searchToolEnabled = "super.quick-chat.search.enabled"
        static let dateTimeToolEnabled = "super.quick-chat.date-time.enabled"
        static let searchProvider = "super.quick-chat.search.provider"
        static let parallelSearchMode = "super.quick-chat.search.parallel.mode"
    }

    private struct OpenCodeModelError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
