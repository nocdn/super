import Foundation

/// ElevenLabs speech to text. Dictation streams to Scribe v3 Live over
/// ElevenLabs' realtime WebSocket while the key is held, with one manual
/// commit at key-up. When the stream fails, the finished WAV goes to
/// Scribe v3, ElevenLabs' file model.
///
/// No keyterms are sent: they add $0.08 an hour (live) and live keyterms are
/// capped at 20 characters, while the dictionary already reaches the cleanup.
nonisolated enum DictateElevenLabs {
    static let realtimeModelID = "scribe_v3_live"
    static let batchModelID = "scribe_v3"
    static let realtimeEndpoint = URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
    static let batchEndpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
    static let warmEndpoint = URL(string: "https://api.elevenlabs.io/")!
    static let requestTimeout: TimeInterval = 60

    /// Scribe v3 Live on 16 kHz PCM16 to match Dictate's converter, with
    /// manual commits (one at key-up).
    static func realtimeRequest(apiKey: String) -> URLRequest {
        var components = URLComponents(url: realtimeEndpoint, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "model_id", value: realtimeModelID),
            URLQueryItem(name: "audio_format", value: "pcm_\(DictateRealtimeStream.sampleRate)"),
            URLQueryItem(name: "commit_strategy", value: "manual"),
        ]

        var request = URLRequest(
            url: components.url!,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        return request
    }

    static func audioMessage(_ pcm16: Data, commit: Bool = false) -> String {
        // Base64 needs no JSON escaping.
        "{\"message_type\":\"input_audio_chunk\",\"audio_base_64\":\"\(pcm16.base64EncodedString())\",\"commit\":\(commit),\"sample_rate\":\(DictateRealtimeStream.sampleRate)}"
    }

    /// An empty chunk that commits everything sent so far.
    static let commitMessage = audioMessage(Data(), commit: true)

    /// Multipart upload of the finished WAV to Scribe v3, as plain text with
    /// no audio-event tags.
    static func batchRequest(
        audioData: Data,
        mimeType: String,
        apiKey: String,
        boundary: String
    ) -> URLRequest {
        func field(_ name: String, _ value: String) -> String {
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        let fields = field("model_id", batchModelID)
            + field("tag_audio_events", "false")
            + field("diarize", "false")
            + "--\(boundary)\r\n"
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
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func batchTranscript(from data: Data) throws -> String {
        struct Response: Decodable { let text: String }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DictateTranscriptionError.malformedResponse(.elevenLabs)
        }
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Scribe v3 Live on ElevenLabs' realtime socket: audio waits for
/// `session_started`, then goes as base64 PCM16 `input_audio_chunk`s, and an
/// empty chunk with `commit: true` at key-up commits the rest. ElevenLabs
/// has no separate done event, so the committed transcript that answers that
/// commit completes the dictation.
///
/// ElevenLabs commits on its own after about 36 s of audio, wherever that
/// falls, and can cut a word in two. Long dictations commit at a pause once
/// 20 s has gone out (ElevenLabs suggests every 20–30 s), or at 33 s without
/// one, so its own commit never comes. Segments are final and joined with
/// spaces.
nonisolated struct DictateElevenLabsRealtimeAdapter: DictateRealtimeAdapter {
    let apiKey: String
    private let commits = CommitLedger()

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    static let segmentAfterSamples = 20 * DictateRealtimeStream.sampleRate
    static let forceSegmentAfterSamples = 33 * DictateRealtimeStream.sampleRate
    /// A 100 ms chunk under -40 dBFS RMS counts as a pause.
    static let pauseRMS: Double = 0.01 * 32_768

    var provider: DictateProvider { .elevenLabs }
    var logName: String { "ElevenLabs" }
    var modelDescription: String { DictateElevenLabs.realtimeModelID }
    var request: URLRequest { DictateElevenLabs.realtimeRequest(apiKey: apiKey) }
    var openingMessages: [DictateRealtimeMessage] { [] }
    /// Audio buffers locally until `session_started` and is not lost.
    var waitsForReady: Bool { true }
    /// Only the commit's answer proves the tail was transcribed; anything
    /// less retries the recording on Scribe v3 instead of pasting a gap.
    var requiresCompletion: Bool { true }
    /// ElevenLabs suggests 0.1–1 s per chunk: 100 ms normally, up to 1 s
    /// when catching up after setup.
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var maximumChunkBytes: Int { DictateRealtimeStream.sampleRate * 2 }
    var finishMessage: DictateRealtimeMessage { .text(DictateElevenLabs.commitMessage) }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage {
        .text(DictateElevenLabs.audioMessage(pcm16, commit: commits.shouldCommit(after: pcm16)))
    }

    /// Commits answer in order, so once every mid-dictation commit has its
    /// answer, the next one is key-up's.
    func finalCompletesAfterFinish() -> Bool {
        commits.allMidDictationCommitsAnswered
    }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let message = try? JSONDecoder().decode(Message.self, from: payload) else {
            return (.ignored, nil)
        }
        switch message.messageType {
        case "session_started":
            return (.ready, message.sessionID)
        case "partial_transcript":
            return (.text(message.text ?? "", isFinal: false), nil)
        case "committed_transcript":
            commits.recordAnswer()
            // Segments are separate commits; a space joins them, and the
            // leading one is trimmed with the finished transcript.
            let text = (message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return (.text(text.isEmpty ? "" : " " + text, isFinal: true), nil)
        case "auth_error":
            return (.failed(statusCode: 401, message: message.failureText), nil)
        case "quota_exceeded":
            return (.failed(statusCode: 402, message: message.failureText), nil)
        case "unaccepted_terms":
            return (.failed(statusCode: 403, message: message.failureText), nil)
        case "rate_limited", "queue_overflow", "resource_exhausted", "commit_throttled":
            return (.failed(statusCode: 429, message: message.failureText), nil)
        case "error", "session_time_limit_exceeded", "input_error", "invalid_request",
             "chunk_size_exceeded", "insufficient_audio_activity", "transcriber_error":
            return (.failed(statusCode: nil, message: message.failureText), nil)
        default:
            return (.ignored, nil)
        }
    }

    static func stream(apiKey: String) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey) else { return nil }
        return DictateRealtimeStream(adapter: DictateElevenLabsRealtimeAdapter(apiKey: apiKey))
    }

    /// Audio since the last commit, and commits sent mid-dictation versus
    /// committed transcripts received. Audio messages are built on the
    /// stream's worker queue; answers are parsed on the socket's.
    private final class CommitLedger: @unchecked Sendable {
        private let lock = NSLock()
        private var samplesSinceCommit = 0
        private var midDictationCommits = 0
        private var answers = 0

        func shouldCommit(after pcm16: Data) -> Bool {
            let samples = pcm16.count / 2
            lock.lock()
            defer { lock.unlock() }
            samplesSinceCommit += samples
            guard samplesSinceCommit >= DictateElevenLabsRealtimeAdapter.segmentAfterSamples else { return false }
            guard samplesSinceCommit >= DictateElevenLabsRealtimeAdapter.forceSegmentAfterSamples
                    || Self.rms(pcm16) < DictateElevenLabsRealtimeAdapter.pauseRMS else { return false }
            samplesSinceCommit = 0
            midDictationCommits += 1
            return true
        }

        func recordAnswer() {
            lock.lock()
            answers += 1
            lock.unlock()
        }

        /// Called after the answer just parsed was recorded.
        var allMidDictationCommitsAnswered: Bool {
            lock.lock()
            defer { lock.unlock() }
            return answers > midDictationCommits
        }

        private static func rms(_ pcm16: Data) -> Double {
            let count = pcm16.count / 2
            guard count > 0 else { return 0 }
            let sum = pcm16.withUnsafeBytes { raw -> Double in
                var sum = 0.0
                for index in 0..<count {
                    let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)))
                    sum += sample * sample
                }
                return sum
            }
            return (sum / Double(count)).squareRoot()
        }
    }

    private struct Message: Decodable {
        let messageType: String
        let text: String?
        let error: String?
        let sessionID: String?

        var failureText: String {
            [messageType, error].compactMap { $0 }.joined(separator: ": ")
        }

        enum CodingKeys: String, CodingKey {
            case messageType = "message_type"
            case text
            case error
            case sessionID = "session_id"
        }
    }
}
