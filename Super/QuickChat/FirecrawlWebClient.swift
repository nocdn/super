import Foundation

nonisolated struct QuickChatWebSource: Codable, Sendable, Equatable {
    let url: URL
    var title: String?

    var displayTitle: String {
        let cleanedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanedTitle, !cleanedTitle.isEmpty, cleanedTitle != url.absoluteString {
            return cleanedTitle
        }
        return url.host() ?? url.absoluteString
    }
}

nonisolated struct QuickChatWebToolResponse: Sendable {
    let content: String
    let sources: [QuickChatWebSource]
    let sessionID: String?

    init(
        content: String,
        sources: [QuickChatWebSource],
        sessionID: String? = nil
    ) {
        self.content = content
        self.sources = sources
        self.sessionID = sessionID
    }
}

nonisolated enum FirecrawlWebClient {
    private static let searchEndpoint = URL(string: "https://api.firecrawl.dev/v2/search")!
    private static let scrapeEndpoint = URL(string: "https://api.firecrawl.dev/v2/scrape")!
    private static let maximumSearchCharacters = 12_000
    private static let maximumScrapeCharacters = 16_000
    private static let maximumResponseBytes = 5_000_000

    struct FirecrawlError: LocalizedError, Sendable {
        let message: String
        var errorDescription: String? { message }
    }

    static func search(
        apiKey: String,
        objective: String,
        queries: [String]
    ) async throws -> QuickChatWebToolResponse {
        let batches = await withTaskGroup(of: IndexedSearch.self) { group in
            for (index, query) in queries.enumerated() {
                group.addTask {
                    do {
                        let response: SearchEnvelope = try await post(
                            endpoint: searchEndpoint,
                            apiKey: apiKey,
                            body: [
                                "query": query,
                                "limit": 5,
                                "sources": ["web"],
                            ]
                        )
                        return IndexedSearch(
                            index: index,
                            query: query,
                            results: response.data.web,
                            error: nil
                        )
                    } catch {
                        return IndexedSearch(
                            index: index,
                            query: query,
                            results: [],
                            error: error.localizedDescription
                        )
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        try Task.checkCancellation()

        let ordered = batches.sorted { $0.index < $1.index }
        guard ordered.contains(where: { $0.error == nil }) else {
            throw FirecrawlError(
                message: ordered.first?.error ?? "Firecrawl search failed."
            )
        }

        var sections: [String] = []
        var sources: [QuickChatWebSource] = []
        for batch in ordered {
            if let error = batch.error {
                sections.append("Query: \(batch.query)\nError: \(error)")
                continue
            }
            let results = batch.results.enumerated().map { index, result in
                let title = result.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let description = result.description?.trimmingCharacters(in: .whitespacesAndNewlines)
                return [
                    "\(index + 1). \(title?.isEmpty == false ? title! : result.url)",
                    "URL: \(result.url)",
                    description?.isEmpty == false ? "Summary: \(description!)" : nil,
                ]
                .compactMap { $0 }
                .joined(separator: "\n")
            }
            sections.append(
                "Query: \(batch.query)\n"
                    + (results.isEmpty ? "No results." : results.joined(separator: "\n\n"))
            )
            sources.append(contentsOf: batch.results.compactMap { result in
                guard let url = validatedWebURL(result.url) else { return nil }
                return QuickChatWebSource(url: url, title: result.title)
            })
        }

        let content = clipped(
            "Search objective: \(objective)\n\n" + sections.joined(separator: "\n\n"),
            maximumCharacters: maximumSearchCharacters
        )
        return QuickChatWebToolResponse(content: content, sources: mergedSources(sources))
    }

    static func scrape(
        apiKey: String,
        urls: [String],
        objective: String
    ) async throws -> QuickChatWebToolResponse {
        let pages = await withTaskGroup(of: IndexedPage.self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    do {
                        let response: ScrapeEnvelope = try await post(
                            endpoint: scrapeEndpoint,
                            apiKey: apiKey,
                            body: [
                                "url": url,
                                "formats": ["markdown"],
                                "onlyMainContent": true,
                                "removeBase64Images": true,
                            ]
                        )
                        return IndexedPage(
                            index: index,
                            requestedURL: url,
                            page: response.data,
                            error: nil
                        )
                    } catch {
                        return IndexedPage(
                            index: index,
                            requestedURL: url,
                            page: nil,
                            error: error.localizedDescription
                        )
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        try Task.checkCancellation()

        let ordered = pages.sorted { $0.index < $1.index }
        guard ordered.contains(where: { $0.page != nil }) else {
            throw FirecrawlError(
                message: ordered.first?.error ?? "Firecrawl could not read the requested pages."
            )
        }

        let perPageLimit = max(1_000, maximumScrapeCharacters / max(ordered.count, 1))
        var sections: [String] = []
        var sources: [QuickChatWebSource] = []
        for item in ordered {
            guard let page = item.page else {
                sections.append("URL: \(item.requestedURL)\nError: \(item.error ?? "Unknown error")")
                continue
            }
            let sourceURL = page.metadata?.sourceURL ?? page.metadata?.url ?? item.requestedURL
            let title = page.metadata?.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let markdown = page.markdown?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            sections.append([
                "Title: \(title?.isEmpty == false ? title! : sourceURL)",
                "URL: \(sourceURL)",
                clipped(markdown.isEmpty ? "No readable page content." : markdown, maximumCharacters: perPageLimit),
            ].joined(separator: "\n"))
            if let url = validatedWebURL(sourceURL) {
                sources.append(QuickChatWebSource(url: url, title: title))
            }
        }

        let content = clipped(
            "Page-reading objective: \(objective)\n\n" + sections.joined(separator: "\n\n"),
            maximumCharacters: maximumScrapeCharacters
        )
        return QuickChatWebToolResponse(content: content, sources: mergedSources(sources))
    }

    private static func post<Response: Decodable>(
        endpoint: URL,
        apiKey: String,
        body: [String: Any]
    ) async throws -> Response {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw FirecrawlError(message: "Firecrawl returned an invalid response.")
        }
        if let declaredLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int.init),
           declaredLength > maximumResponseBytes {
            throw FirecrawlError(message: "Firecrawl returned too much content.")
        }

        var data = Data()
        data.reserveCapacity(max(
            0,
            min(
                http.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init) ?? 0,
                maximumResponseBytes
            )
        ))
        for try await byte in bytes {
            guard data.count < maximumResponseBytes else {
                throw FirecrawlError(message: "Firecrawl returned too much content.")
            }
            data.append(byte)
        }
        guard (200...299).contains(http.statusCode) else {
            switch http.statusCode {
            case 401, 403:
                throw FirecrawlError(message: "Firecrawl rejected the API key.")
            case 429:
                throw FirecrawlError(message: "Firecrawl's rate limit was reached.")
            default:
                let detail = String(decoding: data.prefix(2_048), as: UTF8.self)
                throw FirecrawlError(
                    message: "Firecrawl HTTP \(http.statusCode): \(detail)"
                )
            }
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw FirecrawlError(message: "Firecrawl returned malformed JSON.")
        }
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

    private static func validatedWebURL(_ string: String) -> URL? {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host() != nil else {
            return nil
        }
        return url
    }

    private static func clipped(_ value: String, maximumCharacters: Int) -> String {
        guard value.count > maximumCharacters else { return value }
        return String(value.prefix(maximumCharacters)) + "\n[Content truncated by Super]"
    }

    private struct SearchEnvelope: Decodable, Sendable {
        let data: SearchData
    }

    private struct SearchData: Decodable, Sendable {
        let web: [SearchResult]
    }

    private struct SearchResult: Decodable, Sendable {
        let url: String
        let title: String?
        let description: String?
    }

    private struct ScrapeEnvelope: Decodable, Sendable {
        let data: ScrapePage
    }

    private struct ScrapePage: Decodable, Sendable {
        let markdown: String?
        let metadata: ScrapeMetadata?
    }

    private struct ScrapeMetadata: Decodable, Sendable {
        let title: String?
        let sourceURL: String?
        let url: String?
    }

    private struct IndexedSearch: Sendable {
        let index: Int
        let query: String
        let results: [SearchResult]
        let error: String?
    }

    private struct IndexedPage: Sendable {
        let index: Int
        let requestedURL: String
        let page: ScrapePage?
        let error: String?
    }
}
