import Foundation

nonisolated enum QuickChatModelDiscoveryClient {
    private static let fireworksModelsEndpoint = URL(
        string: "https://api.fireworks.ai/v1/accounts/fireworks/models"
    )!
    private static let openAIModelsEndpoint = URL(string: "https://api.openai.com/v1/models")!
    private static let maximumErrorBytes = 1_024
    private static let maximumResponseBytes = 5_000_000
    private static let maximumFireworksPages = 20
    private static let maximumDiscoveredModels = 4_000

    struct DiscoveryError: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    static func availableModels(
        for provider: QuickChatProvider,
        apiKey: String
    ) async throws -> [QuickChatModel] {
        switch provider {
        case .fireworks:
            return try await fireworksModels(apiKey: apiKey)
        case .openAI:
            return try await openAIModels(apiKey: apiKey)
        case .openCode:
            return []
        }
    }

    static func provisionalModel(
        for provider: QuickChatProvider,
        modelID: String
    ) -> QuickChatModel? {
        if let knownModel = QuickChatProviderCatalog.models(for: provider).first(where: {
            $0.id == modelID
        }) {
            return knownModel
        }
        switch provider {
        case .fireworks:
            return QuickChatModel(
                id: modelID,
                displayName: modelID,
                reasoningEfforts: QuickChatProviderCatalog.reasoningEfforts(
                    for: provider,
                    modelID: modelID
                ),
                supportsAttachments: false,
                supportsTools: false
            )
        case .openAI:
            guard let capabilities = openAICapabilities(for: modelID) else {
                return nil
            }
            return QuickChatModel(
                id: modelID,
                displayName: modelID,
                reasoningEfforts: QuickChatProviderCatalog.reasoningEfforts(
                    for: provider,
                    modelID: modelID
                ),
                supportsAttachments: capabilities.supportsAttachments,
                supportsTools: capabilities.supportsTools
            )
        case .openCode:
            return nil
        }
    }

    private static func fireworksModels(apiKey: String) async throws -> [QuickChatModel] {
        var pageToken: String?
        var seenPageTokens = Set<String>()
        var discovered: [QuickChatModel] = []
        var pageCount = 0

        repeat {
            try Task.checkCancellation()
            guard pageCount < maximumFireworksPages else {
                throw DiscoveryError(message: "Fireworks returned too many model pages.")
            }
            pageCount += 1
            var components = URLComponents(
                url: fireworksModelsEndpoint,
                resolvingAgainstBaseURL: false
            )!
            var queryItems = [
                URLQueryItem(name: "filter", value: "supports_serverless=true"),
                URLQueryItem(name: "pageSize", value: "200"),
            ]
            if let pageToken, !pageToken.isEmpty {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            components.queryItems = queryItems

            let page: FireworksModelPage = try await get(
                url: components.url!,
                apiKey: apiKey,
                providerName: "Fireworks"
            )
            discovered.append(contentsOf: page.models.compactMap { model in
                guard model.supportsServerless == true,
                      model.hasConversationConfig,
                      isTextChatModelID(model.name) else {
                    return nil
                }
                let displayName = model.displayName?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return QuickChatModel(
                    id: model.name,
                    displayName: displayName?.isEmpty == false ? displayName! : model.name,
                    reasoningEfforts: QuickChatProviderCatalog.reasoningEfforts(
                        for: .fireworks,
                        modelID: model.name
                    ),
                    supportsAttachments: model.supportsImageInput == true,
                    supportsTools: model.supportsTools == true
                )
            })
            guard discovered.count <= maximumDiscoveredModels else {
                throw DiscoveryError(message: "Fireworks returned too many models.")
            }

            let nextToken = page.nextPageToken?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let nextToken, !nextToken.isEmpty else {
                pageToken = nil
                continue
            }
            guard seenPageTokens.insert(nextToken).inserted else {
                throw DiscoveryError(message: "Fireworks returned a repeated page token.")
            }
            pageToken = nextToken
        } while pageToken != nil

        return uniqueSorted(discovered)
    }

    private static func openAIModels(apiKey: String) async throws -> [QuickChatModel] {
        let response: OpenAIModelList = try await get(
            url: openAIModelsEndpoint,
            apiKey: apiKey,
            providerName: "OpenAI"
        )
        let now = Date().timeIntervalSince1970
        let discovered = response.data.compactMap { model -> QuickChatModel? in
            guard model.shutdownDate.map({ $0 > now }) != false,
                  let capabilities = openAICapabilities(for: model.id) else {
                return nil
            }
            return QuickChatModel(
                id: model.id,
                displayName: model.id,
                reasoningEfforts: QuickChatProviderCatalog.reasoningEfforts(
                    for: .openAI,
                    modelID: model.id
                ),
                supportsAttachments: capabilities.supportsAttachments,
                supportsTools: capabilities.supportsTools
            )
        }
        return uniqueSorted(discovered)
    }

    private static func get<Response: Decodable>(
        url: URL,
        apiKey: String,
        providerName: String
    ) async throws -> Response {
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DiscoveryError(message: "\(providerName) returned an invalid response.")
        }
        if let declaredLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int.init),
           declaredLength > maximumResponseBytes {
            throw DiscoveryError(message: "\(providerName) returned too much model data.")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumResponseBytes else {
                throw DiscoveryError(message: "\(providerName) returned too much model data.")
            }
            data.append(byte)
        }
        guard (200...299).contains(http.statusCode) else {
            switch http.statusCode {
            case 401, 403:
                throw DiscoveryError(message: "\(providerName) rejected the API key.")
            case 429:
                throw DiscoveryError(message: "\(providerName)'s rate limit was reached.")
            default:
                let detail = String(
                    decoding: data.prefix(maximumErrorBytes),
                    as: UTF8.self
                )
                throw DiscoveryError(
                    message: "\(providerName) HTTP \(http.statusCode): \(detail)"
                )
            }
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw DiscoveryError(message: "\(providerName) returned malformed model data.")
        }
    }

    private static func isTextChatModelID(_ id: String) -> Bool {
        let value = id.lowercased()
        let incompatibleMarkers = [
            "embed", "rerank", "image", "flux", "stable-diffusion",
            "audio", "whisper", "transcrib", "speech", "tts", "video",
        ]
        return !incompatibleMarkers.contains(where: value.contains)
    }

    private struct OpenAIModelCapabilities {
        let supportsAttachments: Bool
        let supportsTools: Bool
    }

    private static func openAICapabilities(for id: String) -> OpenAIModelCapabilities? {
        let value = id.lowercased()
        let baseID: String
        if value.hasPrefix("ft:") {
            guard let fineTuneBase = value.dropFirst(3).split(
                separator: ":",
                maxSplits: 1
            ).first else {
                return nil
            }
            baseID = String(fineTuneBase)
        } else {
            baseID = value
        }
        let incompatibleMarkers = [
            "embed", "moderation", "dall-e", "image", "audio", "realtime",
            "transcrib", "whisper", "speech", "tts", "sora", "video",
            "search", "computer-use", "instruct", "deep-research", "-chat", "-pro",
        ]
        guard !incompatibleMarkers.contains(where: baseID.contains) else {
            return nil
        }

        if baseID.hasPrefix("gpt-5")
            || baseID.hasPrefix("gpt-4o")
            || baseID.hasPrefix("gpt-4.1")
            || baseID.hasPrefix("gpt-4.5") {
            return OpenAIModelCapabilities(
                supportsAttachments: true,
                supportsTools: true
            )
        }
        if baseID.hasPrefix("o1-preview") {
            return nil
        }
        if baseID.hasPrefix("o1-mini") {
            return OpenAIModelCapabilities(
                supportsAttachments: false,
                supportsTools: false
            )
        }
        if baseID == "o1" || baseID.hasPrefix("o1-")
            || baseID == "o3" || baseID.hasPrefix("o3-")
            || baseID == "o4-mini" || baseID.hasPrefix("o4-mini-") {
            return OpenAIModelCapabilities(
                supportsAttachments: !baseID.hasPrefix("o3-mini"),
                supportsTools: true
            )
        }
        return nil
    }

    private static func uniqueSorted(_ models: [QuickChatModel]) -> [QuickChatModel] {
        var seen = Set<String>()
        return models
            .filter { seen.insert($0.id).inserted }
            .sorted {
                let comparison = $0.displayName.localizedCaseInsensitiveCompare($1.displayName)
                return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
            }
    }

    private struct FireworksModelPage: Decodable {
        let models: [FireworksModel]
        let nextPageToken: String?
    }

    private struct FireworksModel: Decodable {
        let name: String
        let displayName: String?
        let supportsImageInput: Bool?
        let supportsTools: Bool?
        let supportsServerless: Bool?
        let hasConversationConfig: Bool

        private enum CodingKeys: String, CodingKey {
            case name, displayName, supportsImageInput, supportsTools, supportsServerless
            case conversationConfig
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decode(String.self, forKey: .name)
            displayName = try container.decodeIfPresent(String.self, forKey: .displayName)
            supportsImageInput = try container.decodeIfPresent(
                Bool.self,
                forKey: .supportsImageInput
            )
            supportsTools = try container.decodeIfPresent(Bool.self, forKey: .supportsTools)
            supportsServerless = try container.decodeIfPresent(
                Bool.self,
                forKey: .supportsServerless
            )
            hasConversationConfig = container.contains(.conversationConfig)
                && (try? container.decodeNil(forKey: .conversationConfig)) == false
        }
    }

    private struct OpenAIModelList: Decodable {
        let data: [OpenAIModel]
    }

    private struct OpenAIModel: Decodable {
        let id: String
        let shutdownDate: TimeInterval?

        private enum CodingKeys: String, CodingKey {
            case id
            case shutdownDate = "shutdown_date"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            if let timestamp = try? container.decodeIfPresent(
                TimeInterval.self,
                forKey: .shutdownDate
            ) {
                shutdownDate = timestamp
            } else if let value = try? container.decode(
                String.self,
                forKey: .shutdownDate
            ) {
                shutdownDate = TimeInterval(value)
                    ?? ISO8601DateFormatter().date(from: value)?.timeIntervalSince1970
                    ?? ISO8601DateFormatter().date(
                        from: value + "T00:00:00Z"
                    )?.timeIntervalSince1970
            } else {
                shutdownDate = nil
            }
        }
    }
}
