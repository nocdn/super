import Foundation

nonisolated enum ParallelWebClient {
    private static let searchEndpoint = URL(string: "https://api.parallel.ai/v1/search")!
    private static let extractEndpoint = URL(string: "https://api.parallel.ai/v1/extract")!
    private static let maximumSearchCharacters = 12_000
    private static let maximumExtractCharacters = 16_000
    private static let maximumResponseBytes = 5_000_000

    struct ParallelError: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    static func search(
        apiKey: String,
        objective: String,
        queries: [String],
        mode: QuickChatParallelSearchMode,
        sessionID: String?
    ) async throws -> QuickChatWebToolResponse {
        var body: [String: Any] = [
            "objective": objective,
            "search_queries": queries,
            "mode": mode.rawValue,
            "max_chars_total": maximumSearchCharacters,
        ]
        if let sessionID = cleaned(sessionID) {
            body["session_id"] = sessionID
        }
        let response: SearchEnvelope = try await post(
            endpoint: searchEndpoint,
            apiKey: apiKey,
            body: body
        )

        let resultSections = response.results.enumerated().map { index, result in
            let title = cleaned(result.title) ?? result.url
            let excerpts = result.excerpts
                .compactMap(cleaned)
                .joined(separator: "\n")
            return [
                "\(index + 1). \(title)",
                "URL: \(result.url)",
                cleaned(result.publishDate).map { "Published: \($0)" },
                excerpts.isEmpty ? nil : "Excerpts:\n\(excerpts)",
            ]
            .compactMap { $0 }
            .joined(separator: "\n")
        }
        let content = clipped(
            "Search objective: \(objective)\nSearch queries: \(queries.joined(separator: " | "))\n\n"
                + (resultSections.isEmpty
                    ? "No results."
                    : resultSections.joined(separator: "\n\n")),
            maximumCharacters: maximumSearchCharacters
        )
        let sources = response.results.prefix(20).compactMap { result -> QuickChatWebSource? in
            guard let url = validatedWebURL(result.url) else { return nil }
            return QuickChatWebSource(url: url, title: cleaned(result.title))
        }
        return QuickChatWebToolResponse(
            content: content,
            sources: mergedSources(sources),
            sessionID: cleaned(response.sessionID)
        )
    }

    static func extract(
        apiKey: String,
        urls: [String],
        objective: String,
        sessionID: String?
    ) async throws -> QuickChatWebToolResponse {
        var body: [String: Any] = [
            "urls": urls,
            "max_chars_total": maximumExtractCharacters,
        ]
        if !objective.isEmpty {
            body["objective"] = objective
        }
        if let sessionID = cleaned(sessionID) {
            body["session_id"] = sessionID
        }

        let response: ExtractEnvelope = try await post(
            endpoint: extractEndpoint,
            apiKey: apiKey,
            body: body
        )
        guard !response.results.isEmpty else {
            throw ParallelError(
                message: response.errors.first?.description
                    ?? "Parallel could not read the requested pages."
            )
        }

        let perPageLimit = max(1_000, maximumExtractCharacters / max(response.results.count, 1))
        var sources: [QuickChatWebSource] = []
        var sections = response.results.map { result -> String in
            let title = cleaned(result.title) ?? result.url
            let excerpts = result.excerpts
                .compactMap(cleaned)
                .joined(separator: "\n")
            let content = cleaned(result.fullContent)
                ?? (excerpts.isEmpty ? "No readable page content." : excerpts)
            if let url = validatedWebURL(result.url) {
                sources.append(QuickChatWebSource(url: url, title: cleaned(result.title)))
            }
            return [
                "Title: \(title)",
                "URL: \(result.url)",
                clipped(content, maximumCharacters: perPageLimit),
            ].joined(separator: "\n")
        }
        sections.append(contentsOf: response.errors.map { "Error: \($0.description)" })
        return QuickChatWebToolResponse(
            content: clipped(
                "Page-reading objective: \(objective)\n\n"
                    + sections.joined(separator: "\n\n"),
                maximumCharacters: maximumExtractCharacters
            ),
            sources: mergedSources(sources),
            sessionID: cleaned(response.sessionID)
        )
    }

    private static func post<Response: Decodable>(
        endpoint: URL,
        apiKey: String,
        body: [String: Any]
    ) async throws -> Response {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ParallelError(message: "Parallel returned an invalid response.")
        }
        if let declaredLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int.init),
           declaredLength > maximumResponseBytes {
            throw ParallelError(message: "Parallel returned too much content.")
        }

        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumResponseBytes else {
                throw ParallelError(message: "Parallel returned too much content.")
            }
            data.append(byte)
        }
        guard (200...299).contains(http.statusCode) else {
            switch http.statusCode {
            case 401, 403:
                throw ParallelError(message: "Parallel rejected the API key.")
            case 429:
                throw ParallelError(message: "Parallel's rate limit was reached.")
            default:
                let detail = String(decoding: data.prefix(2_048), as: UTF8.self)
                throw ParallelError(message: "Parallel HTTP \(http.statusCode): \(detail)")
            }
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw ParallelError(message: "Parallel returned malformed JSON.")
        }
    }

    private static func cleaned(_ value: String?) -> String? {
        let value = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    private static func validatedWebURL(_ string: String) -> URL? {
        guard string.count <= 4_096,
              let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              url.host() != nil else {
            return nil
        }
        return url
    }

    private static func mergedSources(
        _ sources: [QuickChatWebSource]
    ) -> [QuickChatWebSource] {
        var merged: [QuickChatWebSource] = []
        var indexByURL: [String: Int] = [:]
        for source in sources {
            let key = source.url.absoluteString
            if let index = indexByURL[key] {
                if merged[index].title?.isEmpty != false, source.title?.isEmpty == false {
                    merged[index].title = source.title
                }
            } else {
                indexByURL[key] = merged.count
                merged.append(source)
            }
        }
        return merged
    }

    private static func clipped(_ value: String, maximumCharacters: Int) -> String {
        guard value.count > maximumCharacters else { return value }
        return String(value.prefix(maximumCharacters)) + "\n[Content truncated by Super]"
    }

    private struct SearchEnvelope: Decodable {
        let results: [SearchResult]
        let sessionID: String?

        private enum CodingKeys: String, CodingKey {
            case results
            case sessionID = "session_id"
        }
    }

    private struct SearchResult: Decodable {
        let url: String
        let title: String?
        let publishDate: String?
        let excerpts: [String]

        private enum CodingKeys: String, CodingKey {
            case url, title, excerpts
            case publishDate = "publish_date"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            url = try container.decode(String.self, forKey: .url)
            title = try container.decodeIfPresent(String.self, forKey: .title)
            publishDate = try container.decodeIfPresent(String.self, forKey: .publishDate)
            excerpts = try container.decodeIfPresent([String].self, forKey: .excerpts) ?? []
        }
    }

    private struct ExtractEnvelope: Decodable {
        let results: [ExtractResult]
        let errors: [ExtractError]
        let sessionID: String?

        private enum CodingKeys: String, CodingKey {
            case results, errors
            case sessionID = "session_id"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            results = try container.decodeIfPresent([ExtractResult].self, forKey: .results) ?? []
            errors = try container.decodeIfPresent([ExtractError].self, forKey: .errors) ?? []
            sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        }
    }

    private struct ExtractResult: Decodable {
        let url: String
        let title: String?
        let excerpts: [String]
        let fullContent: String?

        private enum CodingKeys: String, CodingKey {
            case url, title, excerpts
            case fullContent = "full_content"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            url = try container.decode(String.self, forKey: .url)
            title = try container.decodeIfPresent(String.self, forKey: .title)
            excerpts = try container.decodeIfPresent([String].self, forKey: .excerpts) ?? []
            fullContent = try container.decodeIfPresent(String.self, forKey: .fullContent)
        }
    }

    private struct ExtractError: Decodable {
        let description: String

        private struct DynamicKey: CodingKey {
            let stringValue: String
            let intValue: Int? = nil

            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }

        init(from decoder: Decoder) throws {
            if let value = try? decoder.singleValueContainer().decode(String.self) {
                description = value
                return
            }
            let container = try decoder.container(keyedBy: DynamicKey.self)
            let url = try container.decodeIfPresent(
                String.self,
                forKey: DynamicKey(stringValue: "url")!
            )
            let detail = try container.decodeIfPresent(
                String.self,
                forKey: DynamicKey(stringValue: "content")!
            ) ?? container.decodeIfPresent(
                String.self,
                forKey: DynamicKey(stringValue: "error")!
            ) ?? container.decodeIfPresent(
                String.self,
                forKey: DynamicKey(stringValue: "message")!
            ) ?? container.decodeIfPresent(
                String.self,
                forKey: DynamicKey(stringValue: "error_type")!
            ) ?? "Unknown extraction error"
            description = url.map { "\($0): \(detail)" } ?? detail
        }
    }
}
