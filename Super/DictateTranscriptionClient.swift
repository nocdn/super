import Foundation

nonisolated enum DictateTranscriptionError: LocalizedError, Sendable {
    case missingAPIKey(DictateProvider)
    case emptyAudio
    case missingModel(DictateProvider)
    case invalidAPIKey(DictateProvider)
    case invalidModel(DictateProvider)
    case invalidAudioFormat
    case invalidMIMEType
    case unsupportedAudioFormat(DictateProvider)
    case invalidResponse(DictateProvider)
    case responseTooLarge(DictateProvider)
    case malformedResponse(DictateProvider)
    case emptyTranscript(DictateProvider)
    case unauthorized(DictateProvider)
    case forbidden(DictateProvider)
    case recordingTooLarge(DictateProvider)
    case rateLimited(DictateProvider)
    case serviceUnavailable(DictateProvider, statusCode: Int)
    case httpFailure(DictateProvider, statusCode: Int)
    case timedOut(DictateProvider)
    case networkUnavailable(DictateProvider)
    case networkFailure(DictateProvider)

    var errorDescription: String? {
        switch self {
        case let .missingAPIKey(provider):
            return "Add your \(provider.displayName) API key in Super Settings → Dictate."
        case .emptyAudio:
            return "No recorded audio was provided."
        case .missingModel(.microsoftMAI):
            return "Enter your Microsoft Foundry resource and MAI-Transcribe-2-Streaming deployment in Super Settings → Dictate."
        case let .missingModel(provider):
            return "Select a \(provider.displayName) transcription model."
        case let .invalidAPIKey(provider):
            return "The \(provider.displayName) API key contains invalid characters."
        case let .invalidModel(provider):
            return "The selected \(provider.displayName) model is invalid."
        case .invalidAudioFormat:
            return "The recording format is invalid."
        case .invalidMIMEType:
            return "The recording MIME type is invalid."
        case let .unsupportedAudioFormat(provider):
            return "\(provider.displayName) does not support this recording format."
        case let .invalidResponse(provider):
            return "\(provider.displayName) returned an invalid response."
        case let .responseTooLarge(provider):
            return "\(provider.displayName) returned too much transcription data."
        case let .malformedResponse(provider):
            return "\(provider.displayName) returned malformed transcription data."
        case let .emptyTranscript(provider):
            return "\(provider.displayName) returned an empty transcript."
        case let .unauthorized(provider):
            }
            return "\(provider.displayName) rejected the API key. Check it in Super Settings → Dictate."
        case let .forbidden(provider):
            return "\(provider.displayName) denied access. Check your API key and model access."
        case let .recordingTooLarge(provider):
            return "The recording is too large for \(provider.displayName)."
        case let .rateLimited(provider):
            return "\(provider.displayName)'s rate limit was reached. Try again shortly."
        case let .serviceUnavailable(provider, statusCode):
            return "\(provider.displayName) is temporarily unavailable (HTTP \(statusCode)). Try again."
        case let .httpFailure(provider, statusCode):
            return "\(provider.displayName) could not transcribe the recording (HTTP \(statusCode))."
        case let .timedOut(provider):
            return "\(provider.displayName) took too long to transcribe the recording."
        case let .networkUnavailable(provider):
            return "A network connection is required to use \(provider.displayName)."
        case let .networkFailure(provider):
            return "Could not reach \(provider.displayName). Check your connection and try again."
        }
    }

    /// Live-upload failures that a single-POST retry cannot fix, so the
    /// controller surfaces them instead of paying for a doomed request.
    var isLiveUploadTerminal: Bool {
        switch self {
        case .missingModel, .invalidModel, .recordingTooLarge:
            return true
        default:
            return false
        }
    }

    /// Cloud unreachable: the offline-fallback trigger. Timeouts stay
    /// cloud errors (the server was reached, just slow).
    var isOfflineFallbackTrigger: Bool {
        switch self {
        case .networkUnavailable, .networkFailure:
            return true
        default:
            return false
        }
    }

    /// trigger.
    var isUnauthorized: Bool {
        switch self {
        case .unauthorized:
            return true
        default:
            return false
        }
    }
}

nonisolated enum DictateURLSessionFactory {
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    static func makeSession() -> URLSession {
        URLSession(configuration: makeConfiguration())
    }
}

nonisolated enum DictateTranscriptionTiming {
    static func realTimeFactor(
        elapsedDuration: TimeInterval,
        audioDuration: TimeInterval?
    ) -> Double? {
        guard elapsedDuration.isFinite,
              elapsedDuration >= 0,
              let audioDuration,
              audioDuration.isFinite,
              audioDuration > 0 else {
            return nil
        }
        return elapsedDuration / audioDuration
    }
}

/// Cartesia Ink speech-to-text. Dictation streams to the realtime manual
/// (push-to-talk) endpoint while the key is held (see `DictateCartesiaRealtimeAdapter`); batch
/// `/stt` only serves the `ink-whisper` family, so it is the fallback when
/// the stream fails and a finished WAV is all that is left.
nonisolated enum DictateCartesia {
    static let apiVersion = "2026-08-14"
    static let realtimeEndpoint = URL(
        string: "wss://api.cartesia.ai/stt/websocket"
    )!
    static let batchEndpoint = URL(string: "https://api.cartesia.ai/stt")!
    static let warmEndpoint = URL(string: "https://api.cartesia.ai/")!
    static let batchModelID = "ink-whisper"
    static let sampleRate = 16_000
    static let requestTimeout: TimeInterval = 60

    /// Realtime manual-finalize socket in the picked language, mono 16 kHz
    /// PCM16 to match Dictate's converter. Dictate sends `finalize` itself
    /// on key-up, which is what keeps release-to-text latency low.
    static func realtimeRequest(
        modelID: String,
        language: DictateCartesiaLanguage,
        keyterms: [String] = [],
        apiKey: String
    ) -> URLRequest {
        var components = URLComponents(
            url: realtimeEndpoint,
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "model", value: modelID),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "sample_rate", value: String(sampleRate)),
            URLQueryItem(name: "cartesia_version", value: apiVersion),
            URLQueryItem(name: "language", value: language.code),
        ] + keyterms.map { URLQueryItem(name: "keyterm", value: $0) }
        var request = URLRequest(
            url: components.url!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue(apiVersion, forHTTPHeaderField: "Cartesia-Version")
        return request
    }
}

/// A Microsoft Foundry resource plus the MAI-Transcribe-2-Streaming
/// deployment on it. Accepts the bare resource name or any of its host
/// names or secure resource-root endpoint URLs.
nonisolated struct DictateMicrosoftMAITarget: Equatable, Sendable {
    let resourceName: String
    let deployment: String

    init?(resource: String, deployment: String) {
        let resource = resource.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var host = resource
        if resource.contains("://") {
            guard let url = URLComponents(string: resource),
                  ["https", "wss"].contains(url.scheme),
                  let urlHost = url.host,
                  url.user == nil, url.password == nil, url.port == nil,
                  url.query == nil, url.fragment == nil,
                  url.path.isEmpty || url.path == "/" else { return nil }
            host = urlHost
        }
        for suffix in [".services.ai.azure.com", ".cognitiveservices.azure.com", ".openai.azure.com"]
            where host.hasSuffix(suffix) {
            host.removeLast(suffix.count)
            break
        }
        let deployment = deployment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.count <= 64, host.first != "-", host.last != "-",
              host.unicodeScalars.allSatisfy({
                  ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-"
              }),
              !deployment.isEmpty, deployment.count <= 256,
              deployment.unicodeScalars.allSatisfy({ (32...126).contains($0.value) })
        else { return nil }
        resourceName = host
        self.deployment = deployment
    }

    /// Foundry host serving the realtime transcription socket.
    var realtimeHost: String { "\(resourceName).services.ai.azure.com" }
    /// Speech host of the same resource, serving fast (batch) transcription.
    var speechHost: String { "\(resourceName).cognitiveservices.azure.com" }
}

/// Microsoft AI's MAI-Transcribe-2-Streaming via Foundry. Dictation streams
/// on the realtime socket (see `DictateMicrosoftMAIRealtimeAdapter`); when
/// the stream fails, the finished WAV goes to MAI-Transcribe-2 through the
/// same resource's fast transcription API.
nonisolated enum DictateMicrosoftMAI {
    static let defaultDeployment = "MAI-Transcribe-2-Streaming"
    static let batchModel = "MAI-Transcribe-2"
    static let batchAPIVersion = "2025-10-15"
    static let requestTimeout: TimeInterval = 60

    static func realtimeRequest(target: DictateMicrosoftMAITarget, apiKey: String) -> URLRequest {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = target.realtimeHost
        components.path = "/mai/v1/realtime"
        components.queryItems = [URLQueryItem(name: "intent", value: "transcription")]
        var request = URLRequest(
            url: components.url!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.setValue(apiKey, forHTTPHeaderField: "api-key")
        return request
    }

    /// Transcription-only session: 16 kHz PCM16, a language hint, and no
    /// server turn detection or noise reduction (the only supported values).
    static func sessionUpdateJSON(deployment: String, language: DictateMicrosoftMAILanguage = .automatic) -> String {
        let message: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": DictateRealtimeStream.sampleRate],
                        "transcription": ["model": deployment, "language": language.code as Any? ?? NSNull()],
                        "turn_detection": NSNull(),
                        "noise_reduction": NSNull(),
                    ] as [String: Any],
                ],
            ] as [String: Any],
        ]
        let data = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    static func batchRequest(
        audioData: Data,
        mimeType: String,
        target: DictateMicrosoftMAITarget,
        apiKey: String,
        boundary: String,
        language: DictateMicrosoftMAILanguage = .automatic
    ) -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = target.speechHost
        components.path = "/speechtotext/transcriptions:transcribe"
        components.queryItems = [URLQueryItem(name: "api-version", value: batchAPIVersion)]
        var options: [String: Any] = ["enhancedMode": ["enabled": true, "model": batchModel]]
        if let code = language.code { options["locales"] = [code] }
        let definitionData = try! JSONSerialization.data(withJSONObject: options, options: [.sortedKeys])
        let definition = String(decoding: definitionData, as: UTF8.self)
        let prefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"definition\"\r\n",
            "Content-Type: application/json\r\n",
            "\r\n",
            "\(definition)\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\n",
            "Content-Type: \(mimeType)\r\n",
            "\r\n",
        ].joined()
        var body = Data(prefix.utf8)
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(
            url: components.url!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(apiKey, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func batchTranscript(from data: Data) throws -> String {
        struct Response: Decodable {
            struct Phrase: Decodable { let text: String }
            let combinedPhrases: [Phrase]
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DictateTranscriptionError.malformedResponse(.microsoftMAI)
        }
        return response.combinedPhrases.map(\.text).joined(separator: " ")
    }
}

/// Mistral's Voxtral. Dictation streams to Voxtral Mini Transcribe
/// Realtime 3 while the key is held (see `DictateMistralRealtimeAdapter`):
/// its deltas are final as they arrive, so at key-up only the last
/// streaming-delay's worth of speech is left. When the stream fails, the
/// finished WAV goes to Voxtral Small Transcribe 3, Mistral's most accurate
/// file model.
nonisolated enum DictateMistral {
    static let realtimeModelID = "voxtral-mini-transcribe-realtime-3"
    static let batchModelID = "voxtral-small-transcribe-3"
    static let realtimeEndpoint = URL(string: "wss://api.mistral.ai/v1/audio/transcriptions/realtime")!
    static let batchEndpoint = URL(string: "https://api.mistral.ai/v1/audio/transcriptions")!
    static let warmEndpoint = URL(string: "https://api.mistral.ai/")!
    static let requestTimeout: TimeInterval = 60

    static func realtimeRequest(apiKey: String) -> URLRequest {
        var components = URLComponents(url: realtimeEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "model", value: realtimeModelID)]
        var request = URLRequest(
            url: components.url!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// 16 kHz PCM16 to match Dictate's converter, the picked delay and
    /// language, and the dictionary as context. No turn detection: key-up
    /// ends the dictation. Settings lock once audio starts, so this is the
    /// only update.
    static func sessionUpdateJSON(
        delay: DictateMistralDelay,
        language: DictateMistralLanguage,
        contextBias: [String]
    ) -> String {
        var session: [String: Any] = [
            "audio_format": ["encoding": "pcm_s16le", "sample_rate": DictateRealtimeStream.sampleRate],
            "target_streaming_delay_ms": delay.rawValue,
        ]
        if let code = language.code {
            session["language"] = code
        }
        if !contextBias.isEmpty {
            session["context_bias"] = contextBias
        }
        let message: [String: Any] = ["type": "session.update", "session": session]
        let data = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Multipart upload; each dictionary term is its own `context_bias`
    /// field, as Mistral documents.
    static func batchRequest(
        audioData: Data,
        mimeType: String,
        language: DictateMistralLanguage,
        contextBias: [String],
        apiKey: String,
        boundary: String
    ) -> URLRequest {
        func field(_ name: String, _ value: String) -> String {
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        var fields = field("model", batchModelID)
        if let code = language.code {
            fields += field("language", code)
        }
        for term in contextBias {
            fields += field("context_bias", term)
        }
        fields += "--\(boundary)\r\n"
            + "Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n"
            + "Content-Type: \(mimeType)\r\n\r\n"
        var body = Data(fields.utf8)
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(
            url: batchEndpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func batchTranscript(from data: Data) throws -> String {
        struct Response: Decodable { let text: String }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DictateTranscriptionError.malformedResponse(.mistral)
        }
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

nonisolated enum DictateAssemblyAISync {
    static let endpoint = URL(
        string: "https://sync.assemblyai.com/transcribe"
    )!
    static let warmEndpoint = URL(
        string: "https://sync.assemblyai.com/warm"
    )!
    static let modelHeaderField = "X-AAI-Model"
    static let modelHeaderValue = "universal-3-5-pro"
    static let requestTimeout: TimeInterval = 60

    /// Sync answers within a 30-second server deadline measured from
    /// request start. A chunked stream lives as long as the recording, so
    /// only recordings comfortably under the deadline may stream; longer
    /// ones go single-POST (whose own 30s budget starts at key-up).
    static let maximumLiveStreamDuration: TimeInterval = 25

    static func streamsLive(audioDuration: TimeInterval) -> Bool {
        audioDuration.isFinite && audioDuration >= 0
            && audioDuration <= maximumLiveStreamDuration
    }
}

nonisolated enum DictateTranscriptionClient {
    private static let openRouterEndpoint = URL(
        string: "https://openrouter.ai/api/v1/audio/transcriptions"
    )!
    private static let smallestAIEndpoint = URL(
        string: "https://api.smallest.ai/waves/v1/stt/?model=pulse-pro&language=en&word_timestamps=false&diarize=false&emotion_detection=false"
    )!
    private static let deepgramEndpoint = URL(
        string: "https://api.deepgram.com/v1/listen"
    )!
    private static let assemblyAIEndpoint = URL(
        string: "https://dictation.assemblyai.com/v1/transcribe/live"
    )!
    private static let requestTimeout: TimeInterval = 120
    private static let assemblyAIRequestTimeout: TimeInterval = 90
    /// Dictation accepts at most 120 seconds of 16-bit mono WAV per call.
    /// Fail fast instead of uploading audio the server would reject with 413.
    private static let maximumAssemblyAIAudioBytes =
        120 * 16_000 * 2 + 8_192
    private static let maximumResponseBytes = 2_000_000
    private static let maximumErrorBytes = 4_096
    private static let session = DictateURLSessionFactory.makeSession()

    /// Sync accepts at most 2 minutes per request; same fail-fast bound.
    static let maximumAssemblyAISyncAudioBytes =
        120 * 16_000 * 2 + 8_192

    static func warmupRequest(
        provider: DictateProvider,
        microsoftMAITarget: DictateMicrosoftMAITarget? = nil,
            .shared.currentSession()?.accessToken
    ) -> URLRequest {
        let url: URL
        switch provider {
        case .smallestAI:
            url = URL(string: "https://api.smallest.ai/health")!
        case .cartesia:
            // Credential-free hit that resolves DNS before the socket opens.
            url = DictateCartesia.warmEndpoint
        case .microsoftMAI:
            // Same idea for the user's Foundry resource host.
            url = URL(string: "https://\(microsoftMAITarget?.realtimeHost ?? "ai.azure.com")/")!
        case .mistral:
            url = DictateMistral.warmEndpoint
        case .fishAudio:
            url = DictateFishAudio.warmEndpoint
        case .elevenLabs:
            url = DictateElevenLabs.warmEndpoint
        case .deepgram:
            // Public single-model metadata avoids downloading the full catalog.
            url = URL(string: "https://api.deepgram.com/v1/models/bf05427e-a1f1-4ced-a976-38b2f3533d8d")!
        case .assemblyAI:
            // Unauthenticated no-op that leaves a pooled connection behind.
            url = URL(string: "https://dictation.assemblyai.com/warm")!
        case .assemblyAIRealtime:
            url = DictateAssemblyAIRealtime.warmEndpoint
        case .assemblyAISync:
            // Same no-op on the Sync host. Pre-warming is per host, so the
            // dictation warmup is no use to Sync requests.
            url = DictateAssemblyAISync.warmEndpoint
            // The app's authenticated /warmup when a session exists; the
            // anonymous /geo still pools the connection without one.
        case .localParakeet:
            // The sidecar itself is the warmup: baseURL is nil until ready.
            url = DictateParakeetServer.healthURL
        case .apple:
            // Never sent: Apple's model is on-device, so the controller
            // skips the warmup and the stream's prepare loads the model.
            url = DictateParakeetServer.healthURL
        case .openRouter:
            url = URL(string: "https://openrouter.ai/api/v1/models?limit=1")!
        }
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 5
        )
        request.httpMethod = "GET"
            // Raw JWT like the dictation POST, plus the app's headers.
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(
                "no-cache, no-store, must-revalidate",
                forHTTPHeaderField: "Cache-Control"
            )
        }
        if provider == .assemblyAISync {
            // The warmed path must match the transcription request's.
            request.setValue(
                DictateAssemblyAISync.modelHeaderValue,
                forHTTPHeaderField: DictateAssemblyAISync.modelHeaderField
            )
        }
        return request
    }

    /// Flow sends a credential, because its app warms with one.
    /// Neither failure nor its five-second deadline delays transcription.
    static func warmConnection(
        provider: DictateProvider,
        microsoftMAITarget: DictateMicrosoftMAITarget? = nil
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                do {
                    let (bytes, response) = try await session.bytes(
                        for: warmupRequest(provider: provider, microsoftMAITarget: microsoftMAITarget),
                        delegate: DictateRequestMetricsDelegate(provider: provider, phase: "warmup")
                    )
                    var completed = false
                    defer { if !completed { bytes.task.cancel() } }
                    guard let http = response as? HTTPURLResponse,
                          (200...299).contains(http.statusCode)
                            || [.microsoftMAI, .mistral, .fishAudio, .elevenLabs, .assemblyAIRealtime].contains(provider) else { return false }
                    _ = try await boundedData(from: bytes, maximumBytes: 16 * 1_024, provider: provider)
                    completed = true
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// Transcribes a finished recording. When the provider rejects it as too
    /// long (AssemblyAI's batch endpoints stop at 2 minutes), it is split
    /// at pauses and the pieces' text is joined, so a long dictation whose
    /// live stream dropped can still be transcribed.
    static func transcribe(
        audioData: Data,
        format: String,
        mimeType: String,
        configuration: DictateProviderConfiguration,
        pieceSeconds: Double = 100
    ) async throws -> String {
        do {
            return try await transcribeWhole(
                audioData: audioData,
                format: format,
                mimeType: mimeType,
                configuration: configuration
            )
        } catch let error as DictateTranscriptionError {
            guard case .recordingTooLarge = error,
                  let pieces = DictateWAVPieces.split(audioData, maximumSeconds: pieceSeconds) else {
                throw error
            }
            await SuperLog.info(
                "Dictate recording too long for one request; provider=\(configuration.provider.rawValue); pieces=\(pieces.count); pieceSeconds=\(Int(pieceSeconds))"
            )
            var texts: [String] = []
            for piece in pieces {
                // A piece can still be too long for a stricter provider;
                // it is split again with a shorter maximum.
                let text: String
                do {
                    text = try await transcribe(
                        audioData: piece,
                        format: format,
                        mimeType: mimeType,
                        configuration: configuration,
                        pieceSeconds: pieceSeconds / 2
                    )
                } catch DictateTranscriptionError.emptyTranscript(_) {
                    continue // a silent stretch between sentences
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { texts.append(trimmed) }
            }
            guard !texts.isEmpty else {
                throw DictateTranscriptionError.emptyTranscript(configuration.provider)
            }
            return texts.joined(separator: " ")
        }
    }

    private static func transcribeWhole(
        audioData: Data,
        format: String,
        mimeType: String,
        configuration: DictateProviderConfiguration
    ) async throws -> String {
        try Task.checkCancellation()
        guard !audioData.isEmpty else {
            throw DictateTranscriptionError.emptyAudio
        }

        let apiKey = configuration.apiKey.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if configuration.provider.requiresAPIKey {
            guard !apiKey.isEmpty else {
                throw DictateTranscriptionError.missingAPIKey(configuration.provider)
            }
            guard isSafeHeaderValue(apiKey, maximumCharacters: 8_192) else {
                throw DictateTranscriptionError.invalidAPIKey(configuration.provider)
            }
        }

        let modelID = configuration.modelID.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !modelID.isEmpty else {
            throw DictateTranscriptionError.missingModel(configuration.provider)
        }
        guard isSafeFieldValue(modelID, maximumCharacters: 512) else {
            throw DictateTranscriptionError.invalidModel(configuration.provider)
        }

        let format = try normalizedFormat(format)
        let mimeType = try normalizedMIMEType(mimeType)

        do {
            let transcript: String
            switch configuration.provider {
            case .openRouter:
                transcript = try await transcribeWithOpenRouter(
                    audioData: audioData,
                    format: format,
                    mimeType: mimeType,
                    modelID: modelID,
                    apiKey: apiKey
                )
            case .smallestAI:
                guard modelID == DictateProviderCatalog.pulsePro.id else {
                    throw DictateTranscriptionError.invalidModel(.smallestAI)
                }
                let supportedMIMETypes = [
                    "audio/wav",
                    "audio/x-wav",
                    "application/octet-stream",
                ]
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      supportedMIMETypes.contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.smallestAI)
                }
                transcript = try await transcribeWithSmallestAI(
                    audioData: audioData,
                    apiKey: apiKey
                )
            case .deepgram:
                guard DictateProviderCatalog.models(for: .deepgram).contains(
                    where: { $0.id == modelID }
                ) else {
                    throw DictateTranscriptionError.invalidModel(.deepgram)
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.deepgram)
                }
                transcript = try await transcribeWithDeepgram(
                    audioData: audioData,
                    mimeType: mimeType,
                    modelID: modelID,
                    keyterms: configuration.dictionary,
                    apiKey: apiKey
                )
            case .cartesia:
                guard DictateProviderCatalog.models(for: .cartesia).contains(
                    where: { $0.id == modelID }
                ) else {
                    throw DictateTranscriptionError.invalidModel(.cartesia)
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.cartesia)
                }
                transcript = try await transcribeWithCartesiaBatch(
                    audioData: audioData,
                    mimeType: mimeType,
                    language: configuration.cartesiaLanguage,
                    apiKey: apiKey
                )
            case .microsoftMAI:
                guard let target = configuration.microsoftMAITarget else {
                    throw DictateTranscriptionError.missingModel(.microsoftMAI)
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.microsoftMAI)
                }
                let request = DictateMicrosoftMAI.batchRequest(
                    audioData: audioData,
                    mimeType: mimeType,
                    target: target,
                    apiKey: apiKey,
                    boundary: "Super-Dictate-\(UUID().uuidString)",
                    language: configuration.microsoftMAILanguage
                )
                let data = try await perform(request, provider: .microsoftMAI)
                transcript = try DictateMicrosoftMAI.batchTranscript(from: data)
            case .mistral:
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.mistral)
                }
                let request = DictateMistral.batchRequest(
                    audioData: audioData,
                    mimeType: mimeType,
                    language: configuration.mistralLanguage,
                    contextBias: configuration.dictionary,
                    apiKey: apiKey,
                    boundary: "Super-Dictate-\(UUID().uuidString)"
                )
                let data = try await perform(request, provider: .mistral)
                transcript = try DictateMistral.batchTranscript(from: data)
            case .fishAudio:
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.fishAudio)
                }
                let request = DictateFishAudio.batchRequest(
                    audioData: audioData,
                    mimeType: mimeType,
                    apiKey: apiKey,
                    boundary: "Super-Dictate-\(UUID().uuidString)"
                )
                let data = try await perform(request, provider: .fishAudio)
                transcript = try DictateFishAudio.batchTranscript(from: data)
            case .elevenLabs:
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.elevenLabs)
                }
                let request = DictateElevenLabs.batchRequest(
                    audioData: audioData,
                    mimeType: mimeType,
                    apiKey: apiKey,
                    boundary: "Super-Dictate-\(UUID().uuidString)"
                )
                let data = try await perform(request, provider: .elevenLabs)
                transcript = try DictateElevenLabs.batchTranscript(from: data)
            case .assemblyAI:
                guard modelID == DictateProviderCatalog.assemblyDictation.id else {
                    throw DictateTranscriptionError.invalidModel(.assemblyAI)
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.assemblyAI)
                }
                guard audioData.count <= maximumAssemblyAIAudioBytes else {
                    throw DictateTranscriptionError.recordingTooLarge(.assemblyAI)
                }
                transcript = try await transcribeWithAssemblyAI(
                    audioData: audioData,
                    format: format,
                    mimeType: mimeType,
                    keyterms: configuration.dictionary,
                    apiKey: apiKey
                )
            case .assemblyAISync, .assemblyAIRealtime:
                // Verbatim Sync also backs up a failed Realtime stream.
                // Transcript cleanup is applied by the caller, so this stays
                // a pure STT primitive for the pipeline.
                let supportedModels = DictateProviderCatalog.models(for: configuration.provider)
                guard supportedModels.contains(where: { $0.id == modelID }) else {
                    throw DictateTranscriptionError.invalidModel(configuration.provider)
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.assemblyAISync)
                }
                guard audioData.count <= maximumAssemblyAISyncAudioBytes else {
                    throw DictateTranscriptionError.recordingTooLarge(.assemblyAISync)
                }
                transcript = try await transcribeWithAssemblyAISync(
                    audioData: audioData,
                    format: format,
                    mimeType: mimeType,
                    keyterms: configuration.dictionary,
                    apiKey: apiKey
                )
                    where: { $0.id == modelID }
                ) else {
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                }
                }
                    audioData: audioData,
                    modelID: modelID,
                    context: configuration.llmContext
                )
            case .localParakeet:
                guard DictateProviderCatalog.models(for: .localParakeet).contains(where: { $0.id == modelID }) else {
                    throw DictateTranscriptionError.invalidModel(.localParakeet)
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame,
                      ["audio/wav", "audio/x-wav"].contains(mimeType) else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.localParakeet)
                }
                if modelID == DictateProviderCatalog.phononLocal.id {
                    transcript = try await DictatePhonon.shared.transcribe(wavData: audioData)
                } else if modelID == DictateProviderCatalog.graniteLocal.id {
                    transcript = try await DictateGranite.shared.transcribe(wavData: audioData, dictionary: configuration.dictionary)
                } else if modelID == DictateProviderCatalog.barkProLocal.id {
                    transcript = try await DictateBark.shared.transcribe(wavData: audioData)
                } else if let model = DictateCohereModel(rawValue: modelID) {
                    transcript = try await DictateCohere.backend(model).transcribe(
                        wavData: audioData, recordingID: configuration.recordingID
                    )
                } else {
                    transcript = try await transcribeWithParakeet(audioData: audioData)
                }
            case .apple:
                guard DictateProviderCatalog.models(for: .apple).contains(
                    where: { $0.id == modelID }
                ) else {
                    throw DictateTranscriptionError.invalidModel(.apple)
                }
                guard format.caseInsensitiveCompare("wav") == .orderedSame else {
                    throw DictateTranscriptionError.unsupportedAudioFormat(.apple)
                }
                transcript = try await DictateAppleSpeech.transcribe(
                    wavData: audioData,
                    settings: DictateAppleSpeechSettings(
                        modelID: modelID,
                        localeIdentifier: configuration.appleLocaleIdentifier
                    )
                )
            }

            try Task.checkCancellation()
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DictateTranscriptionError.emptyTranscript(configuration.provider)
            }
            return trimmed
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            throw mappedNetworkError(error, provider: configuration.provider)
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private static func transcribeWithOpenRouter(
        audioData: Data,
        format: String,
        mimeType: String,
        modelID: String,
        apiKey: String
    ) async throws -> String {
        let boundary = "Super-Dictate-\(UUID().uuidString)"
        let request = openRouterRequest(
            audioData: audioData,
            format: format,
            mimeType: mimeType,
            modelID: modelID,
            apiKey: apiKey,
            boundary: boundary
        )

        let data = try await perform(
            request,
            provider: .openRouter
        )
        do {
            return try JSONDecoder().decode(OpenRouterResponse.self, from: data).text
        } catch {
            throw DictateTranscriptionError.malformedResponse(.openRouter)
        }
    }

    private static func transcribeWithSmallestAI(
        audioData: Data,
        apiKey: String
    ) async throws -> String {
        let request = smallestAIRequest(audioData: audioData, apiKey: apiKey)

        let data = try await perform(
            request,
            provider: .smallestAI
        )
        do {
            return try JSONDecoder().decode(SmallestAIResponse.self, from: data)
                .transcription
        } catch {
            throw DictateTranscriptionError.malformedResponse(.smallestAI)
        }
    }

    private static func transcribeWithDeepgram(
        audioData: Data,
        mimeType: String,
        modelID: String,
        keyterms: [String],
        apiKey: String
    ) async throws -> String {
        let request = deepgramRequest(
            audioData: audioData,
            mimeType: mimeType,
            modelID: modelID,
            keyterms: keyterms,
            apiKey: apiKey
        )
        let data = try await perform(request, provider: .deepgram)
        return try deepgramTranscript(from: data)
    }

    private static func transcribeWithCartesiaBatch(
        audioData: Data,
        mimeType: String,
        language: DictateCartesiaLanguage,
        apiKey: String
    ) async throws -> String {
        let request = cartesiaBatchRequest(
            audioData: audioData,
            mimeType: mimeType,
            language: language,
            apiKey: apiKey,
            boundary: "Super-Dictate-\(UUID().uuidString)"
        )
        let data = try await perform(request, provider: .cartesia)
        do {
            return try JSONDecoder().decode(CartesiaBatchResponse.self, from: data).text
        } catch {
            throw DictateTranscriptionError.malformedResponse(.cartesia)
        }
    }

    /// Batch `/stt` with the finished WAV. Only `ink-whisper` is served
    /// here, so the picked Ink model applies to the realtime path alone.
    static func cartesiaBatchRequest(
        audioData: Data,
        mimeType: String,
        language: DictateCartesiaLanguage,
        apiKey: String,
        boundary: String
    ) -> URLRequest {
        let prefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"model\"\r\n",
            "\r\n",
            "\(DictateCartesia.batchModelID)\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"language\"\r\n",
            "\r\n",
            "\(language.code)\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n",
            "Content-Type: \(mimeType)\r\n",
            "\r\n",
        ].joined()
        var body = Data(prefix.utf8)
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var request = URLRequest(
            url: DictateCartesia.batchEndpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: DictateCartesia.requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(DictateCartesia.apiVersion, forHTTPHeaderField: "Cartesia-Version")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private static func transcribeWithAssemblyAI(
        audioData: Data,
        format: String,
        mimeType: String,
        keyterms: [String],
        apiKey: String
    ) async throws -> String {
        let boundary = "Super-Dictate-\(UUID().uuidString)"
        let request = assemblyAIRequest(
            audioData: audioData,
            format: format,
            mimeType: mimeType,
            keyterms: keyterms,
            apiKey: apiKey,
            boundary: boundary
        )
        let data = try await perform(request, provider: .assemblyAI)
        logAssemblyAIServerTiming(data)
        return try assemblyAIFinalText(from: data)
    }

    private static func transcribeWithAssemblyAISync(
        audioData: Data,
        format: String,
        mimeType: String,
        keyterms: [String],
        apiKey: String
    ) async throws -> String {
        let boundary = "Super-Dictate-\(UUID().uuidString)"
        let request = assemblyAISyncRequest(
            audioData: audioData,
            format: format,
            mimeType: mimeType,
            keyterms: keyterms,
            apiKey: apiKey,
            boundary: boundary
        )
        let data = try await perform(request, provider: .assemblyAISync)
        logAssemblyAIServerTiming(data)
        return try assemblyAISyncTranscript(from: data)
    }

    /// raw `Authorization` header. A 401 retries once on a force-reloaded
    /// since it was cached, or a nearly-expired cached token slipped past
    /// the margin. Every request and response is logged in full (modulo
    /// token/audio redaction) so the wire format can be diffed against a
    /// capture of the real app.
        audioData: Data,
        modelID: String,
    ) async throws -> String {
        let (languages, dictionary) = await MainActor.run {
            (
            )
        }
        let transcriptEntityUUID = UUID().uuidString
            audioData: audioData,
            modelID: modelID,
            accessToken: firstToken,
            sessionID: sessionID,
            transcriptEntityUUID: transcriptEntityUUID,
            languages: languages,
            dictionary: dictionary,
            context: context,
            )
        )
            firstRequest,
            audioData: audioData,
            modelID: modelID,
            accessToken: firstToken,
            sessionID: sessionID,
            transcriptEntityUUID: transcriptEntityUUID,
            languages: languages,
            dictionary: dictionary,
            context: context,
            )
        )
        do {
            let startedAt = Date()
            let (data, http) = try await performWithDiagnostics(
                firstRequest,
            )
                data: data,
                httpStatusCode: http.statusCode,
                elapsedSeconds: Date().timeIntervalSince(startedAt)
            )
        } catch let error as DictateTranscriptionError
            where error.isUnauthorized {
                .accessToken(forceReload: true)
            )
                audioData: audioData,
                modelID: modelID,
                accessToken: secondToken,
                sessionID: sessionID,
                transcriptEntityUUID: transcriptEntityUUID,
                languages: languages,
                dictionary: dictionary,
                context: context,
                )
            )
                secondRequest,
                audioData: audioData,
                modelID: modelID,
                accessToken: secondToken,
                sessionID: sessionID,
                transcriptEntityUUID: transcriptEntityUUID,
                languages: languages,
                dictionary: dictionary,
                context: context,
                )
            )
            let startedAt = Date()
            let (data, http) = try await performWithDiagnostics(
                secondRequest,
            )
                data: data,
                httpStatusCode: http.statusCode,
                elapsedSeconds: Date().timeIntervalSince(startedAt)
            )
        }
    }

    /// the HTTP status, all response headers, and a bounded error body
    /// are recorded in Super.log before the standard error mapping, so a
    /// rejected header or malformed body can be inspected after the fact.
    private static func performWithDiagnostics(
        _ request: URLRequest,
        provider: DictateProvider
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(
            for: request,
            delegate: DictateRequestMetricsDelegate(
                provider: provider,
                phase: "transcription"
            )
        )
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw DictateTranscriptionError.invalidResponse(provider)
        }

        guard (200...299).contains(http.statusCode) else {
            let prefix = (try? await boundedData(
                from: bytes,
                maximumBytes: 2_048,
                provider: provider
            )) ?? Data()
            let headers = http.allHeaderFields
                .sorted { String(describing: $0.key) < String(describing: $1.key) }
                .compactMap { key, value -> String? in
                    let name = String(describing: key).lowercased()
                    guard !name.contains("cookie"), !name.contains("authorization") else {
                        return nil
                    }
                    return "\(key)=\(value)"
                }
                .joined(separator: "; ")
            let body = String(data: prefix, encoding: .utf8)
                ?? "<\(prefix.count) binary bytes>"
                "Dictate \(provider.displayName) HTTP failure; status=\(http.statusCode); headers=\(headers); body=\(body)"
            )
            throw httpError(statusCode: http.statusCode, provider: provider)
        }

        if let contentLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int.init),
           contentLength > maximumResponseBytes {
            throw DictateTranscriptionError.responseTooLarge(provider)
        }
        let data = try await boundedData(
            from: bytes,
            maximumBytes: maximumResponseBytes,
            provider: provider
        )
        return (data, http)
    }

    /// On-device transcription via the resident sidecar. Waits (bounded)
    /// for a warming server so a cold first hold still works, slowly.
    private static func transcribeWithParakeet(
        audioData: Data
    ) async throws -> String {
        let result = try await DictateParakeetServer.shared.transcribe(audioData: audioData)
        SuperLog.info(
            "Dictate on-device transcription finished; inferenceMilliseconds=\(result.inferenceMs.map(String.init) ?? "unavailable"); audioDurationMs=\(result.audioDurationMs.map(String.init) ?? "unavailable")"
        )
        return result.text
    }

    private static func perform(
        _ request: URLRequest,
        provider: DictateProvider
    ) async throws -> Data {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(
            for: request,
            delegate: DictateRequestMetricsDelegate(provider: provider, phase: "transcription")
        )
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw DictateTranscriptionError.invalidResponse(provider)
        }

        guard (200...299).contains(http.statusCode) else {
            try await discardDataPrefix(
                from: bytes,
                maximumBytes: maximumErrorBytes
            )
            throw httpError(
                statusCode: http.statusCode,
                provider: provider
            )
        }

        if let contentLength = http.value(forHTTPHeaderField: "Content-Length")
            .flatMap(Int.init),
           contentLength > maximumResponseBytes {
            throw DictateTranscriptionError.responseTooLarge(provider)
        }
        return try await boundedData(
            from: bytes,
            maximumBytes: maximumResponseBytes,
            provider: provider
        )
    }

    static func openRouterRequest(
        audioData: Data,
        format: String,
        mimeType: String,
        modelID: String,
        apiKey: String,
        boundary: String
    ) -> URLRequest {
        let body = multipartBody(
            audioData: audioData,
            format: format,
            mimeType: mimeType,
            modelID: modelID,
            boundary: boundary
        )
        var request = URLRequest(
            url: openRouterEndpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            "https://github.com/bartek",
            forHTTPHeaderField: "HTTP-Referer"
        )
        request.setValue("Super", forHTTPHeaderField: "X-OpenRouter-Title")
        return request
    }

    static func smallestAIRequest(audioData: Data, apiKey: String) -> URLRequest {
        var request = URLRequest(
            url: smallestAIEndpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = audioData
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(String(audioData.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func deepgramRequest(
        audioData: Data,
        mimeType: String,
        modelID: String,
        keyterms: [String] = [],
        apiKey: String
    ) -> URLRequest {
        var components = URLComponents(
            url: deepgramEndpoint,
            resolvingAgainstBaseURL: false
        )!
        components.queryItems = [
            URLQueryItem(name: "model", value: modelID),
            URLQueryItem(name: "smart_format", value: "true"),
            URLQueryItem(name: "diarize", value: "false"),
            URLQueryItem(name: "utterances", value: "false"),
            URLQueryItem(name: "multichannel", value: "false"),
        ] + keyterms.map { URLQueryItem(name: "keyterm", value: $0) }
        var request = URLRequest(
            url: components.url!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = audioData
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        request.setValue(String(audioData.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func deepgramTranscript(from data: Data) throws -> String {
        let response: DeepgramResponse
        do {
            response = try JSONDecoder().decode(DeepgramResponse.self, from: data)
        } catch {
            throw DictateTranscriptionError.malformedResponse(.deepgram)
        }
        guard let transcript = response.results.channels.first?
            .alternatives.first?.transcript else {
            throw DictateTranscriptionError.malformedResponse(.deepgram)
        }
        return transcript
    }

    /// Dictation takes one POST with two multipart parts: the `config` JSON
    /// object first, then the audio. Config `{}` means defaults, including
    /// the default cleanup rewrite. Auth is the raw API key, no `Bearer`.
    static func assemblyAIRequest(
        audioData: Data,
        format: String,
        mimeType: String,
        keyterms: [String] = [],
        apiKey: String,
        boundary: String
    ) -> URLRequest {
        let body = assemblyAIMultipartBody(
            audioData: audioData,
            format: format,
            mimeType: mimeType,
            configJSON: assemblyAIConfigJSON(keyterms: keyterms),
            boundary: boundary
        )
        var request = URLRequest(
            url: assemblyAIEndpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: assemblyAIRequestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// The cleaned-up dictation in `llm_response`, falling back to the
    /// verbatim `text` when the best-effort rewrite failed or came back blank.
    static func assemblyAIFinalText(from data: Data) throws -> String {
        let response: AssemblyAIResponse
        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            response = try decoder.decode(AssemblyAIResponse.self, from: data)
        } catch {
            throw DictateTranscriptionError.malformedResponse(.assemblyAI)
        }
        if let rewrite = response.llmResponse?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rewrite.isEmpty {
            return rewrite
        }
        return response.text
    }

    /// Sync's verbatim transcript. No rewrite exists here: the caller
    /// applies the local S1-mini rewrite (or none) on top.
    static func assemblyAISyncTranscript(from data: Data) throws -> String {
        struct Response: Decodable {
            let text: String
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data).text
        } catch {
            throw DictateTranscriptionError.malformedResponse(.assemblyAISync)
        }
    }

    /// Sync single-POST request: audio part only, model in a header.
    static func assemblyAISyncRequest(
        audioData: Data,
        format: String,
        mimeType: String,
        keyterms: [String] = [],
        apiKey: String,
        boundary: String
    ) -> URLRequest {
        let body = assemblyAISyncMultipartBody(
            audioData: audioData,
            format: format,
            mimeType: mimeType,
            keyterms: keyterms,
            boundary: boundary
        )
        var request = URLRequest(
            url: DictateAssemblyAISync.endpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: DictateAssemblyAISync.requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.setValue(
            DictateAssemblyAISync.modelHeaderValue,
            forHTTPHeaderField: DictateAssemblyAISync.modelHeaderField
        )
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Audio only, unless there is a dictionary: then a `config` part with
    /// `keyterms_prompt` goes first, the same order the live stream uses.
    private static func assemblyAISyncMultipartBody(
        audioData: Data,
        format: String,
        mimeType: String,
        keyterms: [String],
        boundary: String
    ) -> Data {
        let config = keyterms.isEmpty ? [] : [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"config\"\r\n",
            "Content-Type: application/json\r\n",
            "\r\n",
            "\(assemblyAIConfigJSON(keyterms: keyterms))\r\n",
        ]
        let prefix = (config + [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.\(format)\"\r\n",
            "Content-Type: \(mimeType)\r\n",
            "\r\n",
        ]).joined()
        let suffix = "\r\n--\(boundary)--\r\n"
        let prefixData = Data(prefix.utf8)
        let suffixData = Data(suffix.utf8)
        var body = Data()
        if audioData.count <= Int.max - prefixData.count - suffixData.count {
            body.reserveCapacity(prefixData.count + audioData.count + suffixData.count)
        }
        body.append(prefixData)
        body.append(audioData)
        body.append(suffixData)
        return body
    }

    /// Best-effort server-side split (upload vs. transcription vs. auth) so
    /// logs can show where AssemblyAI time goes. Never throws or redacts:
    /// the timing fields carry no key material. Shared with live uploads.
    static func logAssemblyAIServerTiming(_ data: Data) {
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let fields = json as? [String: Any]
        else { return }
        func milliseconds(_ key: String) -> String {
            if let value = fields[key] as? NSNumber {
                return String(format: "%.1f", value.doubleValue)
            }
            return "unavailable"
        }
        let message = "Dictate AssemblyAI server timing; requestTimeMs=\(milliseconds("request_time_ms")); syncTimeMs=\(milliseconds("sync_time_ms")); authTimeMs=\(milliseconds("auth_time_ms")); audioDurationMs=\(milliseconds("audio_duration_ms"))"
        Task { @MainActor in SuperLog.info(message) }
    }

    /// AssemblyAI config JSON (Dictation and Sync share the field): `{}`
    /// without a dictionary, else `keyterms_prompt`, after any `leading`
    /// fields such as the live stream's audio format.
    static func assemblyAIConfigJSON(
        leading: String = "",
        keyterms: [String]
    ) -> String {
        var fields = leading.isEmpty ? [] : [leading]
        if !keyterms.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let array = (try? encoder.encode(keyterms)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            fields.append(#""keyterms_prompt":"# + array)
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private static func assemblyAIMultipartBody(
        audioData: Data,
        format: String,
        mimeType: String,
        configJSON: String,
        boundary: String
    ) -> Data {
        let prefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"config\"\r\n",
            "Content-Type: application/json\r\n",
            "\r\n",
            "\(configJSON)\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.\(format)\"\r\n",
            "Content-Type: \(mimeType)\r\n",
            "\r\n",
        ].joined()
        let suffix = "\r\n--\(boundary)--\r\n"
        let prefixData = Data(prefix.utf8)
        let suffixData = Data(suffix.utf8)
        var body = Data()
        if audioData.count <= Int.max - prefixData.count - suffixData.count {
            body.reserveCapacity(prefixData.count + audioData.count + suffixData.count)
        }
        body.append(prefixData)
        body.append(audioData)
        body.append(suffixData)
        return body
    }

    private static func multipartBody(
        audioData: Data,
        format: String,
        mimeType: String,
        modelID: String,
        boundary: String
    ) -> Data {
        let prefix = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"model\"\r\n",
            "\r\n",
            "\(modelID)\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"response_format\"\r\n",
            "\r\n",
            "json\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"file\"; filename=\"audio.\(format)\"\r\n",
            "Content-Type: \(mimeType)\r\n",
            "\r\n",
        ].joined()
        let suffix = "\r\n--\(boundary)--\r\n"
        let prefixData = Data(prefix.utf8)
        let suffixData = Data(suffix.utf8)
        var body = Data()
        if audioData.count <= Int.max - prefixData.count - suffixData.count {
            body.reserveCapacity(prefixData.count + audioData.count + suffixData.count)
        }
        body.append(prefixData)
        body.append(audioData)
        body.append(suffixData)
        return body
    }

    private static func boundedData(
        from bytes: URLSession.AsyncBytes,
        maximumBytes: Int,
        provider: DictateProvider
    ) async throws -> Data {
        var data = Data()
        data.reserveCapacity(min(maximumBytes, 64 * 1_024))
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumBytes else {
                throw DictateTranscriptionError.responseTooLarge(provider)
            }
            data.append(byte)
        }
        return data
    }

    private static func discardDataPrefix(
        from bytes: URLSession.AsyncBytes,
        maximumBytes: Int
    ) async throws {
        var discardedByteCount = 0
        for try await _ in bytes {
            try Task.checkCancellation()
            guard discardedByteCount < maximumBytes else { break }
            discardedByteCount += 1
        }
    }

    static func httpError(
        statusCode: Int,
        provider: DictateProvider
    ) -> DictateTranscriptionError {
        switch statusCode {
        case 401:
            return .unauthorized(provider)
        case 403:
            return .forbidden(provider)
        case 413:
            return .recordingTooLarge(provider)
        case 429:
            return .rateLimited(provider)
        case 500...599:
            return .serviceUnavailable(provider, statusCode: statusCode)
        default:
            return .httpFailure(
                provider,
                statusCode: statusCode
            )
        }
    }

    private static func mappedNetworkError(
        _ error: URLError,
        provider: DictateProvider
    ) -> Error {
        if error.code == .cancelled || Task.isCancelled {
            return CancellationError()
        }
        switch error.code {
        case .timedOut:
            return DictateTranscriptionError.timedOut(provider)
        case .notConnectedToInternet, .networkConnectionLost,
             .internationalRoamingOff, .dataNotAllowed:
            return DictateTranscriptionError.networkUnavailable(provider)
        default:
            return DictateTranscriptionError.networkFailure(provider)
        }
    }

    private static func normalizedFormat(_ value: String) throws -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value.count <= 20,
              value.unicodeScalars.allSatisfy(isASCIIFilenameCharacter) else {
            throw DictateTranscriptionError.invalidAudioFormat
        }
        return value.lowercased()
    }

    private static func normalizedMIMEType(_ value: String) throws -> String {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = value.split(
            separator: "/",
            omittingEmptySubsequences: false
        )
        guard !value.isEmpty,
              value.count <= 128,
              components.count == 2,
              components.allSatisfy({ component in
                  !component.isEmpty
                      && component.unicodeScalars.allSatisfy(isASCIIMITokenCharacter)
              }) else {
            throw DictateTranscriptionError.invalidMIMEType
        }
        return value.lowercased()
    }

    private static func isASCIIFilenameCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...90, 97...122:
            return true
        default:
            return scalar == "-" || scalar == "_" || scalar == "+"
        }
    }

    private static func isASCIIMITokenCharacter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 48...57, 65...90, 97...122:
            return true
        default:
            return scalar == "-" || scalar == "." || scalar == "+" || scalar == "_"
        }
    }

    private static func isSafeHeaderValue(
        _ value: String,
        maximumCharacters: Int
    ) -> Bool {
        !value.isEmpty
            && value.count <= maximumCharacters
            && value.unicodeScalars.allSatisfy { scalar in
                (33...126).contains(scalar.value)
            }
    }

    private static func isSafeFieldValue(
        _ value: String,
        maximumCharacters: Int
    ) -> Bool {
        isSafeHeaderValue(value, maximumCharacters: maximumCharacters)
    }

    private struct OpenRouterResponse: Decodable {
        let text: String
    }

    private struct CartesiaBatchResponse: Decodable {
        let text: String
    }

    private struct SmallestAIResponse: Decodable {
        let transcription: String
    }

    private struct DeepgramResponse: Decodable {
        let results: Results

        struct Results: Decodable {
            let channels: [Channel]
        }

        struct Channel: Decodable {
            let alternatives: [Alternative]
        }

        struct Alternative: Decodable {
            let transcript: String
        }
    }

    private struct AssemblyAIResponse: Decodable {
        let text: String
        let llmResponse: String?
        let llmError: String?
    }
}

nonisolated final class DictateRequestMetricsDelegate: NSObject, URLSessionTaskDelegate {
    private let provider: DictateProvider
    private let phase: String

    init(provider: DictateProvider, phase: String) {
        self.provider = provider
        self.phase = phase
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        // A redirect would warm a different route and could download arbitrary data.
        completionHandler(phase == "warmup" ? nil : request)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        for transaction in metrics.transactionMetrics {
            let message = "Dictate HTTP timing; provider=\(provider.rawValue); phase=\(phase); reusedConnection=\(transaction.isReusedConnection); protocol=\(transaction.networkProtocolName ?? "unknown"); dnsMilliseconds=\(Self.milliseconds(transaction.domainLookupStartDate, transaction.domainLookupEndDate)); connectMilliseconds=\(Self.milliseconds(transaction.connectStartDate, transaction.connectEndDate)); tlsMilliseconds=\(Self.milliseconds(transaction.secureConnectionStartDate, transaction.secureConnectionEndDate)); uploadMilliseconds=\(Self.milliseconds(transaction.requestStartDate, transaction.requestEndDate)); responseWaitMilliseconds=\(Self.milliseconds(transaction.requestEndDate, transaction.responseStartDate))"
            Task { @MainActor in SuperLog.info(message) }
        }
    }

    private static func milliseconds(_ start: Date?, _ end: Date?) -> String {
        guard let start, let end else { return "unavailable" }
        return String(format: "%.1f", max(0, end.timeIntervalSince(start)) * 1_000)
    }
}
