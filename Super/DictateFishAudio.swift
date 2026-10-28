import Foundation

// MARK: - MessagePack

/// The MessagePack subset Fish Audio's realtime socket speaks: every
/// message is one map in a binary frame, and audio travels as raw `bin`.
/// Maps encode with sorted keys so messages are deterministic.
nonisolated indirect enum DictateMessagePack: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([DictateMessagePack])
    case map([String: DictateMessagePack])

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return Int(exactly: value)
        case .double(let value): return Int(exactly: value)
        default: return nil
        }
    }

    subscript(key: String) -> DictateMessagePack? {
        if case .map(let map) = self { return map[key] }
        return nil
    }

    // MARK: Encoding

    var encoded: Data {
        var data = Data()
        encode(into: &data)
        return data
    }

    private func encode(into data: inout Data) {
        switch self {
        case .null:
            data.append(0xc0)
        case .bool(let value):
            data.append(value ? 0xc3 : 0xc2)
        case .int(let value):
            Self.encode(value, into: &data)
        case .double(let value):
            data.append(0xcb)
            Self.appendBigEndian(value.bitPattern, to: &data)
        case .string(let value):
            let bytes = Data(value.utf8)
            switch bytes.count {
            case ..<32: data.append(0xa0 | UInt8(bytes.count))
            case ..<0x100: data.append(0xd9); data.append(UInt8(bytes.count))
            case ..<0x1_0000: data.append(0xda); Self.appendBigEndian(UInt16(bytes.count), to: &data)
            default: data.append(0xdb); Self.appendBigEndian(UInt32(bytes.count), to: &data)
            }
            data.append(bytes)
        case .binary(let value):
            switch value.count {
            case ..<0x100: data.append(0xc4); data.append(UInt8(value.count))
            case ..<0x1_0000: data.append(0xc5); Self.appendBigEndian(UInt16(value.count), to: &data)
            default: data.append(0xc6); Self.appendBigEndian(UInt32(value.count), to: &data)
            }
            data.append(value)
        case .array(let values):
            switch values.count {
            case ..<16: data.append(0x90 | UInt8(values.count))
            case ..<0x1_0000: data.append(0xdc); Self.appendBigEndian(UInt16(values.count), to: &data)
            default: data.append(0xdd); Self.appendBigEndian(UInt32(values.count), to: &data)
            }
            for value in values { value.encode(into: &data) }
        case .map(let map):
            switch map.count {
            case ..<16: data.append(0x80 | UInt8(map.count))
            case ..<0x1_0000: data.append(0xde); Self.appendBigEndian(UInt16(map.count), to: &data)
            default: data.append(0xdf); Self.appendBigEndian(UInt32(map.count), to: &data)
            }
            for key in map.keys.sorted() {
                DictateMessagePack.string(key).encode(into: &data)
                map[key]!.encode(into: &data)
            }
        }
    }

    private static func encode(_ value: Int64, into data: inout Data) {
        switch value {
        case 0...0x7f: data.append(UInt8(value))
        case -32..<0: data.append(UInt8(bitPattern: Int8(value)))
        case 0..<0x100: data.append(0xcc); data.append(UInt8(value))
        case 0..<0x1_0000: data.append(0xcd); appendBigEndian(UInt16(value), to: &data)
        case 0..<0x1_0000_0000: data.append(0xce); appendBigEndian(UInt32(value), to: &data)
        case 0...: data.append(0xcf); appendBigEndian(UInt64(value), to: &data)
        case Int64(Int8.min)...: data.append(0xd0); data.append(UInt8(bitPattern: Int8(value)))
        case Int64(Int16.min)...: data.append(0xd1); appendBigEndian(UInt16(bitPattern: Int16(value)), to: &data)
        case Int64(Int32.min)...: data.append(0xd2); appendBigEndian(UInt32(bitPattern: Int32(value)), to: &data)
        default: data.append(0xd3); appendBigEndian(UInt64(bitPattern: value), to: &data)
        }
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    // MARK: Decoding

    enum DecodingError: Error { case truncated, invalid, trailingBytes }

    /// One complete value; trailing bytes are an error.
    static func decode(_ data: Data) throws -> DictateMessagePack {
        var reader = Reader(bytes: [UInt8](data))
        let value = try reader.value(depth: 0)
        guard reader.offset == reader.bytes.count else { throw DecodingError.trailingBytes }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func byte() throws -> UInt8 {
            guard offset < bytes.count else { throw DecodingError.truncated }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, count <= bytes.count - offset else { throw DecodingError.truncated }
            defer { offset += count }
            return bytes[offset..<(offset + count)]
        }

        mutating func unsigned(_ width: Int) throws -> UInt64 {
            try take(width).reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func value(depth: Int) throws -> DictateMessagePack {
            guard depth < 64 else { throw DecodingError.invalid }
            let tag = try byte()
            switch tag {
            case 0x00...0x7f: return .int(Int64(tag))
            case 0x80...0x8f: return try map(Int(tag & 0x0f), depth: depth)
            case 0x90...0x9f: return try array(Int(tag & 0x0f), depth: depth)
            case 0xa0...0xbf: return try string(Int(tag & 0x1f))
            case 0xc0: return .null
            case 0xc2: return .bool(false)
            case 0xc3: return .bool(true)
            case 0xc4: return .binary(Data(try take(Int(try unsigned(1)))))
            case 0xc5: return .binary(Data(try take(Int(try unsigned(2)))))
            case 0xc6: return .binary(Data(try take(Int(try unsigned(4)))))
            case 0xc7: return try skipExtension(Int(try unsigned(1)))
            case 0xc8: return try skipExtension(Int(try unsigned(2)))
            case 0xc9: return try skipExtension(Int(try unsigned(4)))
            case 0xca: return .double(Double(Float(bitPattern: UInt32(try unsigned(4)))))
            case 0xcb: return .double(Double(bitPattern: try unsigned(8)))
            case 0xcc: return .int(Int64(try unsigned(1)))
            case 0xcd: return .int(Int64(try unsigned(2)))
            case 0xce: return .int(Int64(try unsigned(4)))
            case 0xcf:
                let value = try unsigned(8)
                guard let exact = Int64(exactly: value) else { return .double(Double(value)) }
                return .int(exact)
            case 0xd0: return .int(Int64(Int8(bitPattern: UInt8(try unsigned(1)))))
            case 0xd1: return .int(Int64(Int16(bitPattern: UInt16(try unsigned(2)))))
            case 0xd2: return .int(Int64(Int32(bitPattern: UInt32(try unsigned(4)))))
            case 0xd3: return .int(Int64(bitPattern: try unsigned(8)))
            case 0xd4: return try skipExtension(1)
            case 0xd5: return try skipExtension(2)
            case 0xd6: return try skipExtension(4)
            case 0xd7: return try skipExtension(8)
            case 0xd8: return try skipExtension(16)
            case 0xd9: return try string(Int(try unsigned(1)))
            case 0xda: return try string(Int(try unsigned(2)))
            case 0xdb: return try string(Int(try unsigned(4)))
            case 0xdc: return try array(Int(try unsigned(2)), depth: depth)
            case 0xdd: return try array(Int(try unsigned(4)), depth: depth)
            case 0xde: return try map(Int(try unsigned(2)), depth: depth)
            case 0xdf: return try map(Int(try unsigned(4)), depth: depth)
            case 0xe0...0xff: return .int(Int64(Int8(bitPattern: tag)))
            default: throw DecodingError.invalid
            }
        }

        mutating func string(_ count: Int) throws -> DictateMessagePack {
            guard let text = String(bytes: try take(count), encoding: .utf8) else { throw DecodingError.invalid }
            return .string(text)
        }

        mutating func array(_ count: Int, depth: Int) throws -> DictateMessagePack {
            guard count <= bytes.count - offset else { throw DecodingError.truncated }
            var values: [DictateMessagePack] = []
            values.reserveCapacity(count)
            for _ in 0..<count { values.append(try value(depth: depth + 1)) }
            return .array(values)
        }

        mutating func map(_ count: Int, depth: Int) throws -> DictateMessagePack {
            guard count <= (bytes.count - offset) / 2 else { throw DecodingError.truncated }
            var map: [String: DictateMessagePack] = [:]
            for _ in 0..<count {
                guard case .string(let key) = try value(depth: depth + 1) else { throw DecodingError.invalid }
                map[key] = try value(depth: depth + 1)
            }
            return .map(map)
        }

        /// Extension types (timestamps) carry nothing Super reads.
        mutating func skipExtension(_ count: Int) throws -> DictateMessagePack {
            _ = try take(1 + count)
            return .null
        }
    }
}

// MARK: - Fish Audio

/// How Fish's realtime socket splits a dictation into turns. A committed
/// turn is final on the Mac, so splitting during speech leaves less to
/// finish at key-up; each turn is punctuated on its own.
nonisolated enum DictateFishAudioTurnMode: String, CaseIterable, Identifiable, Sendable {
    /// Fish's own end-of-turn model, which listens for finished thoughts.
    case smart = "auto"
    /// Fixed silence detection.
    case pauses = "vad"
    /// One turn until key-up (Fish still commits every 60 s).
    case off = "manual"

    static let pauseSilenceMilliseconds = 1_000

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smart: return "Smart"
        case .pauses: return "On pauses"
        case .off: return "Off"
        }
    }
}

/// Fish Audio speech to text. Dictation streams to `transcribe-stream-1`
/// over Fish's MessagePack WebSocket while the key is held; turns commit as
/// you speak and `audio_done` at key-up commits the rest. When the stream
/// fails, the finished WAV goes to `transcribe-1-pro`, Fish's file model.
nonisolated enum DictateFishAudio {
    static let realtimeModelID = "transcribe-stream-1"
    static let batchModelID = "transcribe-1-pro"
    static let realtimeEndpoint = URL(string: "wss://api.fish.audio/v1/asr/realtime")!
    static let batchEndpoint = URL(string: "https://api.fish.audio/v1/asr")!
    static let warmEndpoint = URL(string: "https://api.fish.audio/")!
    static let requestTimeout: TimeInterval = 60
    /// Fish's documented `context.terms` caps.
    static let maximumTerms = 100
    static let maximumTermCharacters = 32

    static func realtimeRequest(apiKey: String) -> URLRequest {
        var request = URLRequest(
            url: realtimeEndpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: requestTimeout
        )
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(realtimeModelID, forHTTPHeaderField: "model")
        return request
    }

    /// The dictionary terms Fish accepts: at most 100, each ≤ 32 characters.
    static func contextTerms(_ terms: [String]) -> [String] {
        Array(terms.filter { !$0.isEmpty && $0.count <= maximumTermCharacters }.prefix(maximumTerms))
    }

    /// 16 kHz PCM16 to match Dictate's converter, plain text (no speaker
    /// tags, drafts or timestamps), the picked turn mode, and the
    /// dictionary as `context.terms`. Must be the first message.
    static func configMessage(turnMode: DictateFishAudioTurnMode, terms: [String]) -> Data {
        var turnDetection: [String: DictateMessagePack] = ["mode": .string(turnMode.rawValue)]
        if turnMode == .pauses {
            turnDetection["silence_timeout_ms"] = .int(Int64(DictateFishAudioTurnMode.pauseSilenceMilliseconds))
        }
        var config: [String: DictateMessagePack] = [
            "type": .string("config"),
            "protocol_version": .int(1),
            "audio": .map([
                "format": .string("pcm_s16le"),
                "sample_rate": .int(Int64(DictateRealtimeStream.sampleRate)),
                "channels": .int(1),
            ]),
            "turn_detection": .map(turnDetection),
            "results": .map([
                "drafts": .bool(false),
                "diarize": .bool(false),
            ]),
        ]
        let terms = contextTerms(terms)
        if !terms.isEmpty {
            config["context"] = .map(["terms": .array(terms.map { .string($0) })])
        }
        return DictateMessagePack.map(config).encoded
    }

    static func audioMessage(_ pcm16: Data) -> Data {
        DictateMessagePack.map(["type": .string("audio"), "data": .binary(pcm16)]).encoded
    }

    static let audioDoneMessage = DictateMessagePack.map(["type": .string("audio_done")]).encoded

    /// Multipart upload of the finished WAV, as plain text: no speaker
    /// markers, timestamps or `[laughter]`-style event tags.
    static func batchRequest(audioData: Data, mimeType: String, apiKey: String, boundary: String) -> URLRequest {
        func field(_ name: String, _ value: String) -> String {
            "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        }
        let fields = field("ignore_timestamps", "true")
            + field("diarize", "false")
            + field("tag_audio_events", "false")
            + "--\(boundary)\r\n"
            + "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.wav\"\r\n"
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
        // A header, not a form field; anything else is silently served by transcribe-1.
        request.setValue(batchModelID, forHTTPHeaderField: "model")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue(String(body.count), forHTTPHeaderField: "Content-Length")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    static func batchTranscript(from data: Data) throws -> String {
        struct Response: Decodable { let text: String }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw DictateTranscriptionError.malformedResponse(.fishAudio)
        }
        return response.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// `transcribe-stream-1` on Fish Audio's realtime socket: the config goes
/// first, audio waits for `session_started`, 100 ms PCM16 `audio` messages
/// follow, and `audio_done` at key-up commits the open turn. Each
/// `committed` turn is final; `session_done` means nothing else is coming.
nonisolated struct DictateFishAudioRealtimeAdapter: DictateRealtimeAdapter {
    let apiKey: String
    let turnMode: DictateFishAudioTurnMode
    let terms: [String]

    var provider: DictateProvider { .fishAudio }
    var logName: String { "Fish Audio" }
    var modelDescription: String { "\(DictateFishAudio.realtimeModelID) turns=\(turnMode.rawValue)" }
    var request: URLRequest { DictateFishAudio.realtimeRequest(apiKey: apiKey) }
    var openingMessages: [DictateRealtimeMessage] {
        [.data(DictateFishAudio.configMessage(turnMode: turnMode, terms: terms))]
    }
    /// Audio settings lock with the config; audio buffers locally until
    /// `session_started` and is not lost.
    var waitsForReady: Bool { true }
    /// Only `session_done` proves every turn was committed; anything less
    /// retries the recording on the file model instead of pasting a gap.
    var requiresCompletion: Bool { true }
    /// Fish asks for 80–100 ms per message: 100 ms is 1,600 samples.
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var maximumChunkBytes: Int { minimumChunkBytes }
    var finishMessage: DictateRealtimeMessage { .data(DictateFishAudio.audioDoneMessage) }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage { .data(DictateFishAudio.audioMessage(pcm16)) }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let message = try? DictateMessagePack.decode(payload),
              let type = message["type"]?.stringValue else {
            return (.ignored, nil)
        }
        let requestID = message["request_id"]?.stringValue
        switch type {
        case "session_started":
            return (.ready, requestID)
        case "committed":
            // "other" turns are noise or another voice; backchannels
            // ("Mm-hm.") are still the speaker's words.
            if message["turn_kind"]?.stringValue == "other" { return (.ignored, requestID) }
            let text = (message["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return (.ignored, requestID) }
            // Turns are separate commits; a space joins them.
            let separator = (message["turn_index"]?.intValue ?? 0) > 0 ? " " : ""
            return (.text(separator + text, isFinal: true), requestID)
        case "session_done":
            return (.completed(nil), requestID ?? message["stats"]?["request_id"]?.stringValue)
        case "error":
            // Recoverable errors keep the session going (an engine error
            // is followed by a degraded commit).
            if message["recoverable"]?.boolValue == true { return (.ignored, requestID) }
            let errorType = message["error_type"]?.stringValue
            let text = [errorType, message["message"]?.stringValue].compactMap { $0 }.joined(separator: ": ")
            let lowered = text.lowercased()
            let statusCode: Int?
            if let code = message["code"]?.intValue, [401, 402, 403, 429].contains(code) {
                statusCode = code
            } else if lowered.contains("unauthorized") || lowered.contains("api key") || lowered.contains("auth") {
                statusCode = 401
            } else {
                statusCode = nil
            }
            return (.failed(statusCode: statusCode, message: text), requestID)
        default:
            return (.ignored, requestID)
        }
    }

    static func stream(
        apiKey: String,
        turnMode: DictateFishAudioTurnMode,
        terms: [String]
    ) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey) else { return nil }
        return DictateRealtimeStream(adapter: DictateFishAudioRealtimeAdapter(
            apiKey: apiKey,
            turnMode: turnMode,
            terms: terms
        ))
    }
}
