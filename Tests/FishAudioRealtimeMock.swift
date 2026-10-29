import AVFoundation
import Foundation
import Network

/// Exercises the real URLSession socket, buffering, PCM conversion and
/// MessagePack framing against a loopback Fish Audio server. Never loads app
/// preferences, reads Keychain, opens a microphone, or contacts Fish.
final class FishAudioRealtimeMock: @unchecked Sendable {
    enum Scenario: CaseIterable { case completed, otherVoiceOnly, disconnected, timedOut, unauthorized }
    private let scenario: Scenario
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Super.Tests.FishAudioRealtimeMock")
    private var connection: NWConnection?
    private var configured = false
    private var started = false
    private var audio = Data()
    private var audioMessages = 0
    private var audioDone = false

    private init(scenario: Scenario) throws {
        self.scenario = scenario
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        listener = try NWListener(using: parameters)
    }

    static func runTests() async throws {
        for scenario in Scenario.allCases {
            let server = try FishAudioRealtimeMock(scenario: scenario)
            let port = try await server.start()
            let stream = DictateRealtimeStream(adapter: LocalAdapter(port: port))
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            buffer.floatChannelData![0].initialize(repeating: 0.25, count: 4_800)
            // Release before session_started: all 300 ms must still reach the
            // server, after the config and before audio_done.
            stream.appendTapBuffer(buffer)
            stream.endAudio()
            do {
                let text = try await stream.finish()
                switch scenario {
                case .completed:
                    precondition(text == "Hello there. And more.", "turns must join in order: \(text)")
                case .otherVoiceOnly:
                    precondition(text.isEmpty, "another voice must not become dictation")
                default:
                    preconditionFailure("\(scenario) must fail rather than paste incomplete text")
                }
            } catch {
                switch scenario {
                case .completed, .otherVoiceOnly: throw error
                case .unauthorized:
                    guard case DictateTranscriptionError.unauthorized(.fishAudio) = error else { throw error }
                case .timedOut:
                    guard case DictateTranscriptionError.timedOut(.fishAudio) = error else { throw error }
                case .disconnected: break
                }
            }
            await server.verifyAndStop()
        }
        print("Fish Audio streaming loopback tests passed (turns, other voice, disconnect, timeout, auth)")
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
                connection.stateUpdateHandler = { [weak self] state in
                    guard let self, case .ready = state else { return }
                    self.receive()
                }
                connection.start(queue: queue)
            }
            listener.start(queue: queue)
        }
    }

    private func receive() {
        connection?.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let data, !data.isEmpty,
               let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                precondition(metadata.opcode == .binary, "Fish rejects text frames")
                self.handle(data)
            }
            if error == nil { self.receive() }
        }
    }

    private func handle(_ data: Data) {
        let message = try! DictateMessagePack.decode(data)
        switch message["type"]?.stringValue {
        case "config":
            precondition(!configured && audio.isEmpty, "config must come first, once")
            precondition(message["audio"]?["sample_rate"] == .int(16_000))
            precondition(message["turn_detection"]?["mode"] == .string("auto"))
            precondition(message["context"]?["terms"] == .array([.string("Super")]))
            configured = true
            queue.asyncAfter(deadline: .now() + 0.08) {
                self.started = true
                self.send(["type": .string("session_started"), "session_id": .string("mock"), "request_id": .string("req")])
            }
        case "audio":
            precondition(started && !audioDone, "audio must follow session_started and precede audio_done")
            guard case .binary(let pcm)? = message["data"] else { preconditionFailure("audio must be bin") }
            precondition(!pcm.isEmpty && pcm.count <= 3_200 && pcm.count.isMultiple(of: 2))
            audio.append(pcm)
            audioMessages += 1
            if audioMessages == 1, scenario == .completed {
                send(["type": .string("committed"), "turn_index": .int(0), "text": .string("Hello there."), "user_turn": .bool(true), "turn_kind": .string("user")])
                send(["type": .string("error"), "error_type": .string("engine_error"), "message": .string("slow"), "recoverable": .bool(true)])
            }
        case "audio_done":
            precondition(started && !audioDone)
            audioDone = true
            precondition(abs(audio.count - 9_600) <= 128, "buffered audio was dropped or duplicated: \(audio.count)")
            let samples = audio.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            precondition(samples.dropFirst(32).dropLast(32).allSatisfy { abs(Int($0) - 8_192) <= 1 }, "audio must be PCM16")
            switch scenario {
            case .completed:
                send(["type": .string("committed"), "turn_index": .int(1), "text": .string("And more."), "turn_kind": .string("user"), "reason": .string("audio_done")])
                send(["type": .string("session_done"), "stats": .map(["turns": .int(2)])])
            case .otherVoiceOnly:
                send(["type": .string("committed"), "turn_index": .int(0), "text": .string("Someone else."), "user_turn": .bool(false), "turn_kind": .string("other")])
                send(["type": .string("session_done"), "stats": .map(["turns": .int(1)])])
            case .disconnected:
                let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
                let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
                connection?.send(content: Data([0x03, 0xe8]), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
            case .timedOut: break
            case .unauthorized:
                send(["type": .string("error"), "code": .int(401), "error_type": .string("unauthorized"), "message": .string("Invalid API key"), "recoverable": .bool(false)])
            }
        default: preconditionFailure("unexpected message: \(message)")
        }
    }

    private func send(_ map: [String: DictateMessagePack]) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .binary)
        let context = NWConnection.ContentContext(identifier: "binary", metadata: [metadata])
        connection?.send(content: DictateMessagePack.map(map).encoded, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func verifyAndStop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                precondition(self.audioDone && self.audioMessages >= 3)
                self.connection?.cancel()
                self.listener.cancel()
                continuation.resume()
            }
        }
    }

    private struct LocalAdapter: DictateRealtimeAdapter {
        let port: UInt16
        private var production: DictateFishAudioRealtimeAdapter {
            DictateFishAudioRealtimeAdapter(apiKey: "loopback-only-test-key", turnMode: .smart, terms: ["Super"])
        }
        var provider: DictateProvider { production.provider }
        var logName: String { "Fish Audio test" }
        var modelDescription: String { production.modelDescription }
        var request: URLRequest {
            var request = production.request
            request.url = URL(string: "ws://127.0.0.1:\(port)/v1/asr/realtime")!
            return request
        }
        var openingMessages: [DictateRealtimeMessage] { production.openingMessages }
        var waitsForOpened: Bool { production.waitsForOpened }
        var waitsForReady: Bool { production.waitsForReady }
        var requiresCompletion: Bool { production.requiresCompletion }
        var minimumChunkBytes: Int { production.minimumChunkBytes }
        var maximumChunkBytes: Int { production.maximumChunkBytes }
        var finishMessage: DictateRealtimeMessage { production.finishMessage }
        func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage { production.audioMessage(pcm16) }
        func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) { production.parse(payload) }
    }
}
