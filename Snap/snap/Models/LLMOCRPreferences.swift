//
//  LLMOCRPreferences.swift
//  snap
//
//  OpenAI OCR settings: Keychain API key, UserDefaults model/effort, model list.
//

import Combine
import Foundation

@MainActor
final class LLMOCRPreferences: ObservableObject {
    static let shared = LLMOCRPreferences()

    @Published private(set) var apiKey: String
    @Published private(set) var modelID: String
    @Published private(set) var reasoningEffort: LLMOCRReasoningEffort
    @Published private(set) var models: [LLMOCRModel]
    @Published private(set) var isLoadingModels = false

    var modelStatusText: String {
        let modelLabel = models.count == 1 ? "model" : "models"
        if isLoadingModels {
            let availableLabel = models.count == 1 ? "model" : "models"
            return "Loading from OpenAI... \(models.count) \(availableLabel) currently available."
        }
        if let modelsError {
            let remainLabel = models.count == 1 ? "model remains" : "models remain"
            return "\(modelsError) \(models.count) \(remainLabel) available."
        }
        guard !trimmedAPIKey.isEmpty else {
            let fallbackLabel = models.count == 1 ? "fallback model" : "fallback models"
            return "Add an API key to refresh. \(models.count) \(fallbackLabel) available."
        }
        if !models.contains(where: { $0.id == modelID }) {
            return "\(models.count) \(modelLabel) available. \(modelID) remains selected as a fallback."
        }
        let discoveredIDs = lastDiscoveredModelIDs
        if !discoveredIDs.isEmpty, !discoveredIDs.contains(modelID) {
            return "\(models.count) \(modelLabel) available. \(modelID) is not in OpenAI's current list and remains selected as a fallback."
        }
        return "\(models.count) \(modelLabel) available."
    }

    var apiKeyStatusText: String {
        keyStoreError ?? "Saved automatically in Keychain."
    }

    var canRefreshModels: Bool {
        !isLoadingModels && !trimmedAPIKey.isEmpty
    }

    var supportedReasoningEfforts: [LLMOCRReasoningEffort] {
        LLMOCRModelCatalog.reasoningEfforts(for: modelID)
    }

    private let defaults: UserDefaults
    private let keyStore: any LLMOCRKeyStoring
    private let session: URLSession
    @Published private var keyStoreError: String?
    private var modelsError: String?
    private var lastDiscoveredModelIDs: Set<String> = []
    private var discoveryTask: Task<Void, Never>?
    private var discoveryGeneration = 0

    init(
        defaults: UserDefaults = .standard,
        keyStore: (any LLMOCRKeyStoring)? = nil,
        session: URLSession = .shared
    ) {
        let keyStore = keyStore ?? LLMOCRKeyStore.shared
        self.defaults = defaults
        self.keyStore = keyStore
        self.session = session

        let storedModelID = Self.storedModelID(
            defaults.string(forKey: PreferenceKey.model)
        )
        modelID = storedModelID
        reasoningEffort = LLMOCRModelCatalog.validatedReasoningEffort(
            defaults.string(forKey: PreferenceKey.reasoningEffort)
                .flatMap(LLMOCRReasoningEffort.init(rawValue:)),
            for: storedModelID
        )
        models = LLMOCRModelCatalog.fallbackModels(preserving: storedModelID)

        do {
            apiKey = try keyStore.loadAPIKey()
            keyStoreError = nil
        } catch {
            apiKey = ""
            keyStoreError = error.localizedDescription
        }
    }

    func setAPIKey(_ value: String) {
        guard apiKey != value else { return }
        do {
            try keyStore.saveAPIKey(value)
            keyStoreError = nil
        } catch {
            keyStoreError = error.localizedDescription
            return
        }
        apiKey = value
        cancelModelDiscovery()
        lastDiscoveredModelIDs = []
        models = LLMOCRModelCatalog.fallbackModels(preserving: modelID)
    }

    func setModelID(_ value: String) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              models.contains(where: { $0.id == value }),
              modelID != value else {
            return
        }
        modelID = value
        defaults.set(value, forKey: PreferenceKey.model)
        applyReasoningEffort(reasoningEffort)
    }

    func setReasoningEffort(_ effort: LLMOCRReasoningEffort) {
        applyReasoningEffort(effort)
    }

    func refreshModels() {
        guard discoveryTask == nil else { return }
        let apiKey = trimmedAPIKey
        guard !apiKey.isEmpty else { return }

        discoveryGeneration &+= 1
        let generation = discoveryGeneration
        isLoadingModels = true
        modelsError = nil
        discoveryTask = Task { [weak self] in
            await self?.loadModels(apiKey: apiKey, generation: generation)
        }
    }

    func configuration() throws -> LLMOCRConfiguration {
        let apiKey = trimmedAPIKey
        guard !apiKey.isEmpty else {
            if let keyStoreError {
                throw LLMOCRConfigurationError.keychain(keyStoreError)
            }
            throw LLMOCRConfigurationError.missingAPIKey
        }
        return LLMOCRConfiguration(
            apiKey: apiKey,
            modelID: modelID,
            reasoningEffort: LLMOCRModelCatalog.validatedReasoningEffort(
                reasoningEffort,
                for: modelID
            )
        )
    }

    private var trimmedAPIKey: String {
        apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func applyReasoningEffort(_ effort: LLMOCRReasoningEffort) {
        let validated = LLMOCRModelCatalog.validatedReasoningEffort(
            effort,
            for: modelID
        )
        reasoningEffort = validated
        defaults.set(validated.rawValue, forKey: PreferenceKey.reasoningEffort)
    }

    private func loadModels(apiKey: String, generation: Int) async {
        defer {
            if discoveryGeneration == generation {
                isLoadingModels = false
                discoveryTask = nil
            }
        }

        do {
            let discovered = try await LLMOCRModelDiscoveryClient.availableModels(
                apiKey: apiKey,
                session: session
            )
            try Task.checkCancellation()
            guard discoveryGeneration == generation,
                  trimmedAPIKey == apiKey else {
                return
            }
            lastDiscoveredModelIDs = Set(discovered.map(\.id))
            models = LLMOCRModelCatalog.models(
                discovered: discovered,
                selectedModelID: modelID
            )
            applyReasoningEffort(reasoningEffort)
        } catch is CancellationError {
            return
        } catch {
            guard discoveryGeneration == generation, !Task.isCancelled else {
                return
            }
            modelsError = error.localizedDescription
        }
    }

    private func cancelModelDiscovery() {
        discoveryGeneration &+= 1
        discoveryTask?.cancel()
        discoveryTask = nil
        isLoadingModels = false
        modelsError = nil
    }

    private static func storedModelID(_ candidate: String?) -> String {
        let candidate = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return candidate.isEmpty ? LLMOCRConfiguration.defaultModelID : candidate
    }

    private enum PreferenceKey {
        static let model = "snap.ocr.llm.model"
        static let reasoningEffort = "snap.ocr.llm.reasoning-effort"
    }
}
