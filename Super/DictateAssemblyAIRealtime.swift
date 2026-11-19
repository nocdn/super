import Foundation

/// STT 3.7 Realtime in balanced mode. Key-up explicitly endpoints the tail
/// and terminates the session, so silence detection never delays a paste.
nonisolated enum DictateAssemblyAIRealtime {
    static let modelID = "assemblyai-stt-3-7-realtime"
    static let endpoint = URL(string: "wss://streaming.assemblyai.com/v3/ws")!
    static let warmEndpoint = URL(string: "https://streaming.assemblyai.com/")!
    static let forceEndpoint: DictateRealtimeMessage = .text(#"{"type":"ForceEndpoint"}"#)
    static let terminate: DictateRealtimeMessage = .text(#"{"type":"Terminate"}"#)

    static func request(apiKey: String, dictionary: [String]) -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "speech_model", value: modelID),
            URLQueryItem(name: "sample_rate", value: String(DictateRealtimeStream.sampleRate)),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "mode", value: "balanced"),
        ]
        let terms = Array(dictionary.prefix(100))
        if !terms.isEmpty, let data = try? JSONEncoder().encode(terms) {
            components.queryItems?.append(URLQueryItem(
                name: "keyterms_prompt", value: String(decoding: data, as: UTF8.self)
            ))
        }
        var request = URLRequest(
            url: components.url!, cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 30
        )
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        return request
    }
}

nonisolated struct DictateAssemblyAIRealtimeAdapter: DictateRealtimeAdapter {
    let apiKey: String
    let dictionary: [String]
    private let turns = Turns()

    var provider: DictateProvider { .assemblyAIRealtime }
    var logName: String { "AssemblyAI Realtime" }
    var modelDescription: String { DictateAssemblyAIRealtime.modelID }
    var request: URLRequest { DictateAssemblyAIRealtime.request(apiKey: apiKey, dictionary: dictionary) }
    var openingMessages: [DictateRealtimeMessage] { [] }
    var waitsForReady: Bool { true }
    var requiresCompletion: Bool { true }
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var maximumChunkBytes: Int { DictateRealtimeStream.sampleRate * 2 }
    var finishMessage: DictateRealtimeMessage { DictateAssemblyAIRealtime.forceEndpoint }
    var finishMessages: [DictateRealtimeMessage] {
        [DictateAssemblyAIRealtime.forceEndpoint, DictateAssemblyAIRealtime.terminate]
    }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage { .data(pcm16) }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let message = try? JSONDecoder().decode(Message.self, from: payload) else {
            return (.ignored, nil)
        }
        switch message.type {
        case "Begin":
            return (.ready, message.id)
        case "Turn":
            guard let order = message.turnOrder, let text = message.transcript,
                  let ended = message.endOfTurn, let formatted = message.turnIsFormatted else {
                return (.failed(statusCode: nil, message: "Malformed transcription turn"), nil)
            }
            return (turns.apply(order: order, text: text, isFinal: ended && formatted), nil)
        case "Termination":
            // Realtime may not answer ForceEndpoint when a turn already
            // ended. Termination fences every final, including that case.
            return (turns.completed(), nil)
        case "Error", "error":
            let error = message.error ?? "Streaming session failed"
            let lower = error.lowercased()
            let status: Int?
            if lower.contains("concurrent") || lower.contains("rate limit") {
                status = 429
            } else if lower.contains("unauthorized") || lower.contains("api key") || lower.contains("authentication") {
                status = 401
            } else {
                status = nil
            }
            // Keep server messages out of logs: they can echo request data.
            return (.failed(statusCode: status, message: "Streaming error \(message.errorCode ?? 0)"), nil)
        default:
            return (.ignored, nil)
        }
    }

    static func stream(apiKey: String, dictionary: [String]) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey) else { return nil }
        return DictateRealtimeStream(adapter: Self(apiKey: apiKey, dictionary: dictionary))
    }

    /// Messages replace the full text of a turn, rather than append deltas.
    /// Keep finals by their order so repeats and formatting revisions cannot
    /// duplicate words, and never complete from an unconfirmed partial.
    private final class Turns: @unchecked Sendable {
        private let lock = NSLock()
        private var finals: [Int: String] = [:]
        private var pending: [Int: String] = [:]

        func apply(order: Int, text: String, isFinal: Bool) -> DictateRealtimeEvent {
            lock.lock()
            defer { lock.unlock() }
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isFinal {
                let repeated = finals[order] != nil
                finals[order] = text
                pending.removeValue(forKey: order)
                return repeated ? .ignored : .text(text.isEmpty ? "" : " " + text, isFinal: true)
            }
            guard finals[order] == nil else { return .ignored }
            pending[order] = text
            return .text(text.isEmpty ? "" : " " + text, isFinal: false)
        }

        func completed() -> DictateRealtimeEvent {
            lock.lock()
            defer { lock.unlock() }
            guard !pending.values.contains(where: { !$0.isEmpty }) else {
                return .failed(statusCode: nil, message: "Session terminated before the final transcript")
            }
            return .completed(finals.keys.sorted().compactMap { finals[$0] }
                .filter { !$0.isEmpty }.joined(separator: " "))
        }
    }

    private struct Message: Decodable {
        let type: String
        let id: String?
        let turnOrder: Int?
        let transcript: String?
        let endOfTurn: Bool?
        let turnIsFormatted: Bool?
        let error: String?
        let errorCode: Int?

        enum CodingKeys: String, CodingKey {
            case type, id, transcript, error
            case turnOrder = "turn_order"
            case endOfTurn = "end_of_turn"
            case turnIsFormatted = "turn_is_formatted"
            case errorCode = "error_code"
        }
    }
}
