import Foundation

/// Google's Gemini speech to text. Dictation streams to Gemini Transcribe
/// Live 1 over the Live API while the key is held. When the stream fails,
/// the finished WAV goes to Gemini Transcribe 1, the file model.
nonisolated enum DictateGemini {
    static let realtimeModelID = "gemini-transcribe-live-1"
    static let batchModelID = "gemini-transcribe-1"
    static let realtimeEndpoint = URL(
        string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )!
    static let batchEndpoint = URL(
        string: "https://generativelanguage.googleapis.com/v1beta/models/\(batchModelID):generateContent"
    )!
    static let warmEndpoint = URL(string: "https://generativelanguage.googleapis.com/")!
    /// Ten minutes of speech take the file model about 20 s.
    static let requestTimeout: TimeInterval = 90

    /// How long a silence ends a turn. Google's 800 ms puts full stops into
    /// sentences at thinking pauses. Two seconds doesn't, and still finishes
    /// most of a long dictation before key-up: one long turn is slower to
    /// answer, and likelier to be turned away when Google is busy.
    static let turnSilenceMilliseconds = 2_000

    private static func request(_ url: URL, apiKey: String) -> URLRequest {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        // Google's examples put the key in the URL; a header stays out of logs.
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    static func realtimeRequest(apiKey: String) -> URLRequest {
        request(realtimeEndpoint, apiKey: apiKey)
    }

    /// Verbatim (the default mode): Smart rewrites, and obeys spoken editing
    /// commands; Super has its own cleanup.
    private static func transcriptionConfig(language: DictateGeminiLanguage, vocabulary: [String]) -> [String: Any] {
        var config: [String: Any] = [:]
        if let code = language.code { config["languageCodes"] = [code] }
        if !vocabulary.isEmpty { config["customVocabulary"] = vocabulary }
        return config
    }

    static func setupMessage(language: DictateGeminiLanguage, vocabulary: [String]) -> String {
        json(["setup": [
            "model": "models/\(realtimeModelID)",
            "generationConfig": ["responseModalities": ["TEXT"]],
            "inputAudioTranscription": transcriptionConfig(language: language, vocabulary: vocabulary),
            "realtimeInputConfig": ["automaticActivityDetection": ["silenceDurationMs": turnSilenceMilliseconds]],
        ]])
    }

    static func batchRequest(
        audioData: Data,
        mimeType: String,
        language: DictateGeminiLanguage,
        vocabulary: [String],
        apiKey: String
    ) -> URLRequest {
        var request = request(batchEndpoint, apiKey: apiKey)
        request.httpMethod = "POST"
        request.httpBody = Data(json([
            "contents": [["parts": [["inlineData": ["mimeType": mimeType, "data": audioData.base64EncodedString()]]]]],
            "generationConfig": ["audioTranscriptionConfig": transcriptionConfig(language: language, vocabulary: vocabulary)],
        ]).utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Silence comes back without any text, or any parts at all.
    static func batchTranscript(from data: Data) throws -> String {
        struct Response: Decodable {
            let candidates: [Candidate]
            struct Candidate: Decodable { let content: Content? }
            struct Content: Decodable { let parts: [Part]? }
            struct Part: Decodable { let text: String? }
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DictateTranscriptionError.malformedResponse(.gemini)
        }
        // Speech that switches language comes in parts with no spaces between.
        return (response.candidates.first?.content?.parts ?? [])
            .compactMap { $0.text?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func json(_ object: [String: Any]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data ?? Data(), as: UTF8.self)
    }
}

/// Spoken language for Gemini, as the BCP-47 codes Google lists.
nonisolated enum DictateGeminiLanguage: String, CaseIterable, Identifiable, Sendable {
    case automatic = ""
    case english = "en-US"
    case polish = "pl-PL"
    case german = "de-DE"
    case french = "fr-FR"
    case spanish = "es-US"
    case italian = "it-IT"
    case portuguese = "pt-PT"
    case dutch = "nl-NL"

    var id: String { rawValue }
    /// Nil lets Gemini detect the language, and follow a change of it.
    var code: String? { self == .automatic ? nil : rawValue }

    var displayName: String {
        switch self {
        case .automatic: return "Automatic"
        case .english: return "English"
        case .polish: return "Polish"
        case .german: return "German"
        case .french: return "French"
        case .spanish: return "Spanish"
        case .italian: return "Italian"
        case .portuguese: return "Portuguese"
        case .dutch: return "Dutch"
        }
    }
}

/// Gemini Transcribe Live 1 on the Live API's socket. Google finds where
/// speech starts; a two-second silence, or `audioStreamEnd` at key-up, ends
/// the turn, and a second, far better pass over it gives its final text.
/// The quick guesses before that get about one word in eight wrong, so they
/// are never used.
///
/// Every turn closes with `ACTIVITY_END` and how far into the audio it
/// reached, so the one that reached the end answers key-up. Key-up gets no
/// answer at all when no turn was open: nothing was said, or not since the
/// last long silence.
nonisolated struct DictateGeminiRealtimeAdapter: DictateRealtimeAdapter {
    let apiKey: String
    let setupMessage: String
    private let turns = Turns()

    init(apiKey: String, language: DictateGeminiLanguage, vocabulary: [String]) {
        self.apiKey = apiKey
        setupMessage = DictateGemini.setupMessage(language: language, vocabulary: vocabulary)
    }

    var provider: DictateProvider { .gemini }
    var logName: String { "Gemini" }
    var modelDescription: String { DictateGemini.realtimeModelID }
    var request: URLRequest { DictateGemini.realtimeRequest(apiKey: apiKey) }
    var openingMessages: [DictateRealtimeMessage] { [.text(setupMessage)] }
    /// Audio buffers locally until `setupComplete` and is not lost.
    var waitsForReady: Bool { true }
    var requiresCompletion: Bool { true }
    /// Google suggests 100 ms chunks; up to 1 s when catching up after setup.
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var maximumChunkBytes: Int { DictateRealtimeStream.sampleRate * 2 }
    var finishMessage: DictateRealtimeMessage { .text(#"{"realtimeInput":{"audioStreamEnd":true}}"#) }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage {
        turns.recordAudio(pcm16)
        // Base64 needs no JSON escaping.
        return .text(
            #"{"realtimeInput":{"audio":{"data":""# + pcm16.base64EncodedString()
                + #"","mimeType":"audio/pcm;rate=\#(DictateRealtimeStream.sampleRate)"}}}"#
        )
    }

    func willFinish() { turns.willFinish() }
    func finalCompletesAfterFinish() -> Bool { turns.reachedEnd }

    /// Google says it noticed speech up to 0.2 s after key-up. Less of a wait
    /// will do when there has been none to notice.
    var unansweredFinishDelay: TimeInterval? { turns.mayHaveMissedSpeech ? 0.5 : 0.25 }
    func finishWentUnanswered() -> DictateRealtimeEvent { turns.unansweredFinish() }

    /// Errors only come as the reason the socket was closed for.
    func statusCode(forCloseReason reason: String) -> Int? {
        let reason = reason.lowercased()
        if reason.contains("api key") || reason.contains("unauthenticated") { return 401 }
        if reason.contains("permission") { return 403 }
        if reason.contains("quota") || reason.contains("rate limit") { return 429 }
        if reason.contains("high demand") || reason.contains("unavailable") || reason.contains("overloaded") { return 503 }
        return nil
    }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let message = try? JSONDecoder().decode(Message.self, from: payload) else {
            return (.ignored, nil)
        }
        if message.setupComplete != nil { return (.ready, nil) }
        let activity = message.voiceActivity.map(turns.apply) ?? .ignored
        // Turns bring the space between them.
        if let final = message.serverContent?.inputTranscription {
            return (.text(final.text ?? "", isFinal: true), nil)
        }
        if activity == .ignored, let interim = message.serverContent?.interimInputTranscription {
            return (.text(interim.text ?? "", isFinal: false), nil)
        }
        return (activity, nil)
    }

    static func stream(apiKey: String, language: DictateGeminiLanguage, vocabulary: [String]) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey) else { return nil }
        return DictateRealtimeStream(adapter: Self(apiKey: apiKey, language: language, vocabulary: vocabulary))
    }

    /// Which of the audio sent has been answered. Audio messages are built
    /// on the stream's worker queue; answers are parsed on the socket's.
    private final class Turns: @unchecked Sendable {
        /// A chunk over -45 dBFS RMS may hold speech.
        private static let loudRMS = 0.0056 * 32_768
        private static let rate = Double(DictateRealtimeStream.sampleRate)

        private let lock = NSLock()
        private var samplesSent = 0
        private var lastLoudSample = 0
        private var samplesAnswered = 0
        private var isOpen = false
        private var finishing = false
        private var answeredFinish = false

        func recordAudio(_ pcm16: Data) {
            let isLoud = DictateElevenLabsRealtimeAdapter.rms(pcm16) > Self.loudRMS
            lock.withLock {
                samplesSent += pcm16.count / 2
                if isLoud { lastLoudSample = samplesSent }
            }
        }

        func willFinish() { lock.withLock { finishing = true } }

        var reachedEnd: Bool { lock.withLock { answeredFinish } }

        func apply(_ activity: Message.VoiceActivity) -> DictateRealtimeEvent {
            lock.withLock {
                switch activity.type {
                case "ACTIVITY_START":
                    isOpen = true
                case "ACTIVITY_END":
                    isOpen = false
                    if let seconds = activity.seconds { samplesAnswered = Int(seconds * Self.rate) }
                    // Offsets are rounded, to 5 ms so far.
                    if finishing, samplesAnswered >= samplesSent - Int(Self.rate / 10) {
                        answeredFinish = true
                        return .completed(nil)
                    }
                default:
                    break
                }
                return .ignored
            }
        }

        var mayHaveMissedSpeech: Bool { lock.withLock { lastLoudSample > samplesAnswered } }

        func unansweredFinish() -> DictateRealtimeEvent {
            lock.withLock {
                guard finishing, !isOpen else { return .ignored }
                // Never paste with the last words missing: the file model
                // hears the recording again instead.
                return lastLoudSample > samplesAnswered
                    ? .failed(statusCode: nil, message: "The end of the recording went unanswered.")
                    : .completed(nil)
            }
        }
    }

    private struct Message: Decodable {
        let setupComplete: Empty?
        let serverContent: ServerContent?
        let voiceActivity: VoiceActivity?

        struct Empty: Decodable {}
        struct ServerContent: Decodable {
            let inputTranscription: Transcription?
            let interimInputTranscription: Transcription?
        }
        struct Transcription: Decodable { let text: String? }
        struct VoiceActivity: Decodable {
            let type: String?
            let audioOffset: String?
            /// Protobuf durations: "12.720s".
            var seconds: Double? { audioOffset.flatMap { Double($0.dropLast()) } }
        }
    }
}
