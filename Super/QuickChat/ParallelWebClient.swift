//
//  ParallelWebClient.swift
//  testing-chat
//
//  Parallel Search + Extract tools used by the bounded Quick Chat agent loop.
//

import Foundation

enum ParallelWebClient {
    /// Temporary hardcoded key requested for this prototype — rotate later.
    private static let apiKey = "REMOVED"

    private static let searchEndpoint = URL(string: "https://api.parallel.ai/v1/search")!
    private static let extractEndpoint = URL(string: "https://api.parallel.ai/v1/extract")!

    struct Source: Codable, Sendable, Equatable {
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

    struct ToolResponse {
        let content: String
        let sessionID: String?
        let sources: [Source]
    }

    struct ParallelError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func search(
        objective: String,
        queries: [String],
        sessionID: String?
    ) async throws -> ToolResponse {
        var body: [String: Any] = [
            "mode": "turbo",
            "objective": objective,
            "search_queries": queries,
            "max_chars_total": 12_000,
            "client_model": "glm-5.2",
        ]
        if let sessionID {
            body["session_id"] = sessionID
        }
        HotkeyLogger.log(
            "perf.parallel.search.start queries=\(queries.count) objectiveChars=\(objective.count) hasSession=\(sessionID != nil)"
        )
        return try await post(to: searchEndpoint, kind: "search", body: body)
    }

    static func extract(
        urls: [String],
        objective: String,
        sessionID: String?
    ) async throws -> ToolResponse {
        var body: [String: Any] = [
            "urls": urls,
            "objective": objective,
            "max_chars_total": 16_000,
            "client_model": "glm-5.2",
        ]
        if let sessionID {
            body["session_id"] = sessionID
        }
        HotkeyLogger.log(
            "perf.parallel.extract.start urls=\(urls.count) objectiveChars=\(objective.count) hasSession=\(sessionID != nil)"
        )
        return try await post(to: extractEndpoint, kind: "extract", body: body)
    }

    private static func post(
        to endpoint: URL,
        kind: String,
        body: [String: Any]
    ) async throws -> ToolResponse {
        let totalStart = Date()
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let serializeStart = Date()
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let serializeMs = HotkeyLogger.ms(since: serializeStart)
        request.httpBody = bodyData

        HotkeyLogger.log(
            "perf.parallel.request.prepare kind=\(kind) ms=\(serializeMs) bodyBytes=\(bodyData.count) host=\(endpoint.host() ?? "?")"
        )

        let networkStart = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            HotkeyLogger.log(
                "perf.parallel.request.network.failed kind=\(kind) ms=\(HotkeyLogger.ms(since: networkStart)) error=\(error.localizedDescription)"
            )
            throw error
        }
        let networkMs = HotkeyLogger.ms(since: networkStart)

        guard let http = response as? HTTPURLResponse else {
            HotkeyLogger.log(
                "perf.parallel.request.invalid kind=\(kind) networkMs=\(networkMs) totalMs=\(HotkeyLogger.ms(since: totalStart))"
            )
            throw ParallelError(message: "Parallel returned an invalid response.")
        }
        guard (200...299).contains(http.statusCode) else {
            let excerpt = String(
                data: Data(data.prefix(8_192)),
                encoding: .utf8
            ) ?? "<no response body>"
            HotkeyLogger.log(
                "perf.parallel.request.http_error kind=\(kind) status=\(http.statusCode) networkMs=\(networkMs) responseBytes=\(data.count) totalMs=\(HotkeyLogger.ms(since: totalStart))"
            )
            throw ParallelError(message: "Parallel HTTP \(http.statusCode): \(excerpt)")
        }

        let parseStart = Date()
        guard
            let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            HotkeyLogger.log(
                "perf.parallel.request.parse_failed kind=\(kind) networkMs=\(networkMs) responseBytes=\(data.count)"
            )
            throw ParallelError(message: "Parallel returned malformed JSON.")
        }

        let sessionID = object["session_id"] as? String
        let content = String(data: data, encoding: .utf8) ?? "{}"
        let sources = webSources(in: object)
        let parseMs = HotkeyLogger.ms(since: parseStart)
        let totalMs = HotkeyLogger.ms(since: totalStart)

        HotkeyLogger.log(
            "perf.parallel.request.done kind=\(kind) status=\(http.statusCode) serializeMs=\(serializeMs) networkMs=\(networkMs) parseMs=\(parseMs) totalMs=\(totalMs) requestBytes=\(bodyData.count) responseBytes=\(data.count) sources=\(sources.count) hasSession=\(sessionID != nil)"
        )

        return ToolResponse(
            content: content,
            sessionID: sessionID,
            sources: sources
        )
    }

    /// Pulls source title/URL pairs from structured API response objects without
    /// treating arbitrary URLs embedded in page excerpts as separate sources.
    private static func webSources(in value: Any) -> [Source] {
        var discovered: [Source] = []

        func visit(_ value: Any) {
            if let dictionary = value as? [String: Any] {
                let rawURL = Self.value(
                    in: dictionary,
                    named: ["url", "link", "href"]
                ) as? String
                let rawTitle = Self.value(
                    in: dictionary,
                    named: ["title", "name", "page_title"]
                ) as? String
                if let rawURL, let url = validatedWebURL(rawURL) {
                    discovered.append(Source(url: url, title: rawTitle))
                }
                dictionary.values.forEach(visit)
                return
            }
            if let array = value as? [Any] {
                array.forEach(visit)
                return
            }
            guard
                let string = value as? String,
                let url = validatedWebURL(string)
            else {
                return
            }
            discovered.append(Source(url: url, title: nil))
        }

        visit(value)
        var merged: [Source] = []
        var indexByURL: [String: Int] = [:]
        for source in discovered {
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
        guard
            let url = URL(string: string),
            let scheme = url.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            url.host() != nil
        else {
            return nil
        }
        return url
    }

    private static func value(
        in dictionary: [String: Any],
        named candidateNames: Set<String>
    ) -> Any? {
        dictionary.first {
            candidateNames.contains($0.key.lowercased())
        }?.value
    }
}
