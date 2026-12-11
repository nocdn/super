import AVFoundation
import Foundation
import Network

/// Exercises the real socket and stream engine against a loopback Live API.
/// Never loads app preferences, reads Keychain, opens a microphone, or
/// contacts Google.
final class GeminiRealtimeMock: @unchecked Sendable {
    enum Scenario: CaseIterable {
        /// A turn closed by a long silence, then the one key-up ends.
        case turns
        /// Nothing said since the turn closed; key-up gets no answer.
        case alreadyFinal
        /// Words after the closed turn that the server never answers.
        case missingWords
        case busy, badKey
    }

    private let scenario: Scenario
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Super.Tests.GeminiRealtimeMock")
    private var connection: NWConnection?
    private var isSetUp = false
    private var bytes = 0
    private var ended = false

    private init(scenario: Scenario) throws {
        self.scenario = scenario
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
    }

    static func runTests() async throws {
        for scenario in Scenario.allCases {
            let server = try GeminiRealtimeMock(scenario: scenario)
            let stream = DictateRealtimeStream(adapter: LocalAdapter(port: try await server.start()))
            // A second of speech, then a second that is quiet or not.
            append(level: 0.25, to: stream)
            append(level: scenario == .alreadyFinal ? 0.0001 : 0.25, to: stream)
            stream.endAudio()
            let clock = ContinuousClock.now
            let result: Result<String, any Error>
            do { result = .success(try await stream.finish()) } catch { result = .failure(error) }
            let seconds = (ContinuousClock.now - clock) / .seconds(1)
            switch (scenario, result) {
            case (.turns, .success("Hello there. And more.")): break
            case (.alreadyFinal, .success("Hello there.")):
                precondition(seconds < 2, "must not sit out the drain timeout: \(seconds)")
            case (.missingWords, .failure(DictateTranscriptionError.invalidResponse(.gemini))):
                precondition(seconds < 2, "must fail over soon: \(seconds)")
            case (.busy, .failure(DictateTranscriptionError.serviceUnavailable(.gemini, statusCode: 503))): break
            case (.badKey, .failure(DictateTranscriptionError.unauthorized(.gemini))): break
            default: preconditionFailure("\(scenario) gave \(result)")
            }
            server.queue.sync {
                precondition(scenario == .badKey || server.ended, "key-up must end the audio")
                server.connection?.cancel()
                server.listener.cancel()
            }
        }
        print("Gemini streaming loopback tests passed (turns, already final, missing words, busy, auth)")
    }

    private static func append(level: Float, to stream: DictateRealtimeStream) {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000)!
        buffer.frameLength = 16_000
        buffer.floatChannelData![0].initialize(repeating: level, count: 16_000)
        stream.appendTapBuffer(buffer)
    }

    private func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready: continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error): continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [self] connection in
                self.connection = connection
                connection.start(queue: queue)
                receive()
            }
            listener.start(queue: queue)
        }
    }

    private func receive() {
        connection?.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.handle(data) }
            if error == nil { self.receive() }
        }
    }

    private func handle(_ data: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if message["setup"] != nil {
            precondition(!isSetUp && bytes == 0, "setup must come first, once")
            if scenario == .badKey { return close(1008, "API key not valid. Please pass a valid API key.") }
            queue.asyncAfter(deadline: .now() + 0.08) {
                self.isSetUp = true
                self.send(#"{"setupComplete":{}}"#)
                self.send(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_START","audioOffset":"0s"}}"#)
            }
            return
        }
        guard let input = message["realtimeInput"] as? [String: Any] else { preconditionFailure("unexpected message: \(message)") }
        precondition(isSetUp && !ended, "audio belongs between setup and the end")
        if let audio = input["audio"] as? [String: String] {
            precondition(audio["mimeType"] == "audio/pcm;rate=16000")
            let before = bytes
            bytes += Data(base64Encoded: audio["data"]!)!.count
            guard before == 0 else { return }
            finishTurn("Hello there.", at: "1s")
        } else {
            precondition(input["audioStreamEnd"] as? Bool == true)
            precondition(abs(bytes - 64_000) <= 128, "audio was dropped or duplicated: \(bytes)")
            ended = true
            switch scenario {
            case .turns:
                send(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_START","audioOffset":"1.300s"}}"#)
                send(#"{"serverContent":{"interimInputTranscription":{"text":" And door"}}}"#)
                queue.asyncAfter(deadline: .now() + 0.8) { self.finishTurn(" And more.", at: "2s") }
            case .busy:
                close(1011, "This model is currently experiencing high demand. Please try again later.")
            case .alreadyFinal, .missingWords, .badKey: break
            }
        }
    }

    private func finishTurn(_ text: String, at offset: String) {
        send(#"{"serverContent":{"inputTranscription":{"text":"\#(text)"}}}"#)
        send(#"{"serverContent":{"generationComplete":true}}"#)
        send(#"{"serverContent":{},"voiceActivity":{"type":"ACTIVITY_END","audioOffset":"\#(offset)"}}"#)
    }

    /// Google sends its JSON in binary frames.
    private func send(_ json: String) {
        let context = NWConnection.ContentContext(identifier: "json", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        connection?.send(content: Data(json.utf8), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func close(_ code: UInt16, _ reason: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = code == 1008 ? .protocolCode(.policyViolation) : .protocolCode(.internalServerError)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        connection?.send(content: Data(reason.utf8), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private struct LocalAdapter: DictateRealtimeAdapter {
        let port: UInt16
        let production = DictateGeminiRealtimeAdapter(apiKey: "loopback-only-test-key", language: .english, vocabulary: [])
        var provider: DictateProvider { production.provider }
        var logName: String { "Gemini test" }
        var modelDescription: String { production.modelDescription }
        var request: URLRequest {
            var request = production.request
            request.url = URL(string: "ws://127.0.0.1:\(port)/")!
            return request
        }
        var openingMessages: [DictateRealtimeMessage] { production.openingMessages }
        var waitsForReady: Bool { production.waitsForReady }
        var requiresCompletion: Bool { production.requiresCompletion }
        var minimumChunkBytes: Int { production.minimumChunkBytes }
        var maximumChunkBytes: Int { production.maximumChunkBytes }
        var finishMessage: DictateRealtimeMessage { production.finishMessage }
        var unansweredFinishDelay: TimeInterval? { production.unansweredFinishDelay }
        func finishWentUnanswered() -> DictateRealtimeEvent { production.finishWentUnanswered() }
        func statusCode(forCloseReason reason: String) -> Int? { production.statusCode(forCloseReason: reason) }
        func finalCompletesAfterFinish() -> Bool { production.finalCompletesAfterFinish() }
        func willFinish() { production.willFinish() }
        func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage { production.audioMessage(pcm16) }
        func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) { production.parse(payload) }
    }
}
