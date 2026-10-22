import AVFoundation
import Foundation
import Network

/// Exercises the real URLSession socket, buffering, PCM conversion and
/// finalization against a loopback server. Never loads app preferences,
/// reads Keychain, opens a microphone, or contacts Microsoft.
final class MicrosoftMAIRealtimeMock: @unchecked Sendable {
    enum Scenario: CaseIterable { case completed, empty, disconnected, timedOut, unauthorized }
    private let scenario: Scenario
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Super.Tests.MicrosoftMAIRealtimeMock")
    private var connection: NWConnection?
    private var greeted = false
    private var configured = false
    private var audio = Data()
    private var appends = 0
    private var committed = false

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
            let server = try MicrosoftMAIRealtimeMock(scenario: scenario)
            let port = try await server.start()
            let adapter = LocalAdapter(port: port)
            let stream = DictateRealtimeStream(adapter: adapter)
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            buffer.floatChannelData![0].initialize(repeating: 0.25, count: 4_800)
            // Release before the server greeting: all 300 ms must still
            // reach it, ordered after configuration and before commit.
            stream.appendTapBuffer(buffer)
            stream.endAudio()
            do {
                let text = try await stream.finish()
                switch scenario {
                case .completed:
                    precondition(text == "Hello there!", "must use the complete final, without duplicating deltas")
                case .empty:
                    precondition(text.isEmpty, "an empty final must discard an old provisional suffix")
                default:
                    preconditionFailure("\(scenario) must fail rather than paste incomplete text")
                }
            } catch {
                switch scenario {
                case .completed, .empty: throw error
                case .unauthorized:
                    guard case DictateTranscriptionError.unauthorized(.microsoftMAI) = error else { throw error }
                case .timedOut:
                    guard case DictateTranscriptionError.timedOut(.microsoftMAI) = error else { throw error }
                case .disconnected: break
                }
            }
            await server.verifyAndStop()
        }
        print("Microsoft AI streaming loopback tests passed (completion, empty final, disconnect, timeout, auth)")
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
                    self.queue.asyncAfter(deadline: .now() + 0.12) {
                        self.greeted = true
                        self.send(#"{"type":"session.created","session":{"id":"mock"}}"#)
                    }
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
               context?.protocolMetadata(definition: NWProtocolWebSocket.definition) is NWProtocolWebSocket.Metadata {
                self.handle(data)
            }
            if error == nil { self.receive() }
        }
    }

    private func handle(_ data: Data) {
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        switch object["type"] as? String {
        case "session.update":
            precondition(greeted, "session.update must wait for session.created")
            precondition(!configured && audio.isEmpty)
            let session = object["session"] as! [String: Any]
            let input = (session["audio"] as! [String: Any])["input"] as! [String: Any]
            precondition((input["transcription"] as! [String: Any])["model"] as? String == "test-deployment")
            precondition((input["transcription"] as! [String: Any])["language"] as? String == "pl")
            queue.asyncAfter(deadline: .now() + 0.08) {
                self.configured = true
                self.send(#"{"type":"session.updated","session":{"id":"mock"}}"#)
            }
        case "input_audio_buffer.append":
            precondition(configured && !committed, "audio must follow configuration and precede commit")
            let pcm = Data(base64Encoded: object["audio"] as! String)!
            precondition(!pcm.isEmpty && pcm.count <= 3_200 && pcm.count.isMultiple(of: 2))
            audio.append(pcm)
            appends += 1
            if appends == 1 {
                send(#"{"type":"conversation.item.input_audio_transcription.delta","delta":"Hello"}"#)
                send(#"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":" world"}"#)
                send(#"{"type":"conversation.item.input_audio_transcription.intermediate","intermediate":" there"}"#)
            }
        case "input_audio_buffer.commit":
            precondition(configured && !committed)
            committed = true
            precondition(abs(audio.count - 9_600) <= 128, "buffered audio was dropped or duplicated: \(audio.count)")
            let samples = audio.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            precondition(samples.dropFirst(32).dropLast(32).allSatisfy { abs(Int($0) - 8_192) <= 1 }, "audio must be PCM16, without a WAV header")
            send(#"{"type":"input_audio_buffer.committed"}"#)
            switch scenario {
            case .completed:
                send(#"{"type":"conversation.item.input_audio_transcription.delta","delta":" there!"}"#)
                send(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":"Hello there!"}"#)
            case .empty:
                send(#"{"type":"conversation.item.input_audio_transcription.completed","transcript":""}"#)
            case .disconnected:
                let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
                let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
                connection?.send(content: Data([0x03, 0xe8]), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
            case .timedOut: break
            case .unauthorized:
                send(#"{"type":"error","error":{"code":"invalid_api_key","message":"Invalid API key"}}"#)
            }
        default: preconditionFailure("unexpected message: \(object)")
        }
    }

    private func send(_ text: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection?.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func verifyAndStop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                precondition(self.committed && self.appends >= 3)
                self.connection?.cancel()
                self.listener.cancel()
                continuation.resume()
            }
        }
    }

    private struct LocalAdapter: DictateRealtimeAdapter {
        let port: UInt16
        private var production: DictateMicrosoftMAIRealtimeAdapter {
            DictateMicrosoftMAIRealtimeAdapter(
                target: DictateMicrosoftMAITarget(resource: "test-resource", deployment: "test-deployment")!,
                apiKey: "loopback-only-test-key", language: .polish
            )
        }
        var provider: DictateProvider { production.provider }
        var logName: String { "Microsoft AI test" }
        var modelDescription: String { production.modelDescription }
        var request: URLRequest {
            var request = production.request
            request.url = URL(string: "ws://127.0.0.1:\(port)/mai/v1/realtime?intent=transcription")!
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
