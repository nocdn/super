import Foundation

/// STT 3.7 streaming: balanced Realtime uses a termination fence; manual
/// Realtime-Agent can return its confirmed final before session cleanup.
nonisolated enum DictateAssemblyAIRealtime {
    static let modelID = "assemblyai-stt-3-7-realtime"
    static let agentModelID = "assemblyai-stt-3-7-realtime-agent"
    /// Checkpoint before the 60 s turn limit and the configured 60 s silence limit.
    static let checkpointSamples = 30 * DictateRealtimeStream.sampleRate
    static let minimumAudioBytes = DictateRealtimeStream.sampleRate / 20 * 2
    static let endpoint = URL(string: "wss://streaming.assemblyai.com/v3/ws")!
    static let warmEndpoint = URL(string: "https://streaming.assemblyai.com/")!
    static let forceEndpoint: DictateRealtimeMessage = .text(#"{"type":"ForceEndpoint"}"#)
    static let terminate: DictateRealtimeMessage = .text(#"{"type":"Terminate"}"#)

    static func request(apiKey: String, dictionary: [String], modelID: String = DictateAssemblyAIRealtime.modelID) -> URLRequest {
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "speech_model", value: modelID),
            URLQueryItem(name: "sample_rate", value: String(DictateRealtimeStream.sampleRate)),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "mode", value: modelID == agentModelID ? "manual" : "balanced"),
        ]
        if modelID == agentModelID {
            components.queryItems?.append(URLQueryItem(name: "max_turn_silence", value: "60000"))
        }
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
    let modelID: String
    private let turns: Turns

    init(apiKey: String, dictionary: [String], modelID: String = DictateAssemblyAIRealtime.modelID) {
        self.apiKey = apiKey
        self.dictionary = dictionary
        self.modelID = modelID
        turns = Turns(manual: modelID == DictateAssemblyAIRealtime.agentModelID)
    }

    var provider: DictateProvider { .assemblyAIRealtime }
    var logName: String { "AssemblyAI Realtime" }
    var modelDescription: String { modelID }
    var request: URLRequest { DictateAssemblyAIRealtime.request(apiKey: apiKey, dictionary: dictionary, modelID: modelID) }
    var openingMessages: [DictateRealtimeMessage] { [] }
    var waitsForReady: Bool { true }
    var requiresCompletion: Bool { true }
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var maximumChunkBytes: Int { DictateRealtimeStream.sampleRate * 2 }
    var finishMessage: DictateRealtimeMessage { DictateAssemblyAIRealtime.forceEndpoint }
    var finishMessages: [DictateRealtimeMessage] {
        turns.needsTerminationFence
            ? [DictateAssemblyAIRealtime.forceEndpoint, DictateAssemblyAIRealtime.terminate]
            : [DictateAssemblyAIRealtime.forceEndpoint]
    }
    var cleanupMessage: DictateRealtimeMessage? {
        turns.needsTerminationFence ? nil : DictateAssemblyAIRealtime.terminate
    }
    func willFinish() { turns.willFinish() }
    var supportsReleaseCheckpoint: Bool { modelID == DictateAssemblyAIRealtime.agentModelID }
    func releaseCheckpointMessage() -> DictateRealtimeMessage? {
        turns.releaseCheckpoint() ? DictateAssemblyAIRealtime.forceEndpoint : nil
    }
    func audioMessages(_ pcm16: Data) -> [DictateRealtimeMessage] {
        turns.checkpoint(after: pcm16.count / 2)
            ? [audioMessage(pcm16), DictateAssemblyAIRealtime.forceEndpoint] : [audioMessage(pcm16)]
    }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage {
        // A release/checkpoint can flush less than a normal packet. Keep
        // every captured sample and pad only its end with digital silence
        // so even these fragments meet the recommended 50 ms wire size.
        var audio = pcm16
        if audio.count < DictateAssemblyAIRealtime.minimumAudioBytes {
            audio.append(Data(count: DictateAssemblyAIRealtime.minimumAudioBytes - audio.count))
        }
        return .data(audio)
    }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let message = try? JSONDecoder().decode(Message.self, from: payload) else {
            return (.ignored, nil)
        }
        switch message.type {
        case "Begin":
            if modelID == DictateAssemblyAIRealtime.agentModelID,
               (message.configuration?.model != modelID || message.configuration?.mode != "manual") {
                return (.failed(statusCode: nil, message: "Manual streaming configuration was not confirmed"), message.id)
            }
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

    static func stream(apiKey: String, dictionary: [String], modelID: String = DictateAssemblyAIRealtime.modelID) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey) else { return nil }
        return DictateRealtimeStream(adapter: Self(apiKey: apiKey, dictionary: dictionary, modelID: modelID))
    }

    /// Messages replace the full text of a turn, rather than append deltas.
    /// Keep finals by their order so repeats and formatting revisions cannot
    /// duplicate words, and never complete from an unconfirmed partial.
    private final class Turns: @unchecked Sendable {
        private let lock = NSLock()
        private var finals: [Int: String] = [:]
        private var pending: [Int: String] = [:]
        private let manual: Bool
        private var samplesSinceEndpoint = 0
        private var requestedEndpoints = 0
        private var finishing = false
        private var ambiguous = false
        private var lastEndpointAt = ProcessInfo.processInfo.systemUptime

        init(manual: Bool) { self.manual = manual }

        var needsTerminationFence: Bool {
            lock.lock()
            defer { lock.unlock() }
            return !manual || ambiguous
        }

        func checkpoint(after samples: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard manual else { return false }
            samplesSinceEndpoint += samples
            guard samplesSinceEndpoint >= DictateAssemblyAIRealtime.checkpointSamples else { return false }
            samplesSinceEndpoint = 0
            recordEndpoint()
            return true
        }

        func willFinish() {
            lock.lock()
            defer { lock.unlock() }
            guard !finishing else { return }
            finishing = true
            if manual { recordEndpoint() }
        }

        func releaseCheckpoint() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard manual, !finishing, !ambiguous else { return false }
            samplesSinceEndpoint = 0
            recordEndpoint()
            return true
        }

        private func recordEndpoint() {
            let now = ProcessInfo.processInfo.systemUptime
            // A suspended/stalled client may have crossed a server safety
            // limit. Use the termination fence when matching is ambiguous.
            if now - lastEndpointAt >= 55 { ambiguous = true }
            lastEndpointAt = now
            requestedEndpoints += 1
        }

        func apply(order: Int, text: String, isFinal: Bool) -> DictateRealtimeEvent {
            lock.lock()
            defer { lock.unlock() }
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if isFinal {
                let repeated = finals[order] != nil
                finals[order] = text
                pending.removeValue(forKey: order)
                if manual, !repeated {
                    // Manual mode promises one formatted final per forced
                    // endpoint. An unsolicited one requires the safe fence.
                    if finals.count > requestedEndpoints { ambiguous = true }
                    if finishing, !ambiguous, finals.count == requestedEndpoints {
                        return completedLocked()
                    }
                }
                return repeated ? .ignored : .text(text.isEmpty ? "" : " " + text, isFinal: true)
            }
            guard finals[order] == nil else { return .ignored }
            pending[order] = text
            return .text(text.isEmpty ? "" : " " + text, isFinal: false)
        }

        func completed() -> DictateRealtimeEvent {
            lock.lock()
            defer { lock.unlock() }
            return completedLocked()
        }

        private func completedLocked() -> DictateRealtimeEvent {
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
        let configuration: Configuration?

        struct Configuration: Decodable { let model: String; let mode: String }

        enum CodingKeys: String, CodingKey {
            case type, id, transcript, error, configuration
            case turnOrder = "turn_order"
            case endOfTurn = "end_of_turn"
            case turnIsFormatted = "turn_is_formatted"
            case errorCode = "error_code"
        }
    }
}
