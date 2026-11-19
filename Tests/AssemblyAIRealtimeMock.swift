import AVFoundation
import Foundation
import Network

/// The real stream engine against a loopback v3 server. No app preferences,
/// Keychain, microphone, or external network access is needed.
final class AssemblyAIRealtimeMock: @unchecked Sendable {
    enum Scenario: CaseIterable {
        case completed, alreadyFinal, silence, unfinishedTail, disconnected, timedOut, unauthorized
    }
    private let scenario: Scenario
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Super.Tests.AssemblyAIRealtimeMock")
    private var connection: NWConnection?
    private var audioBytes = 0
    private var finishCommands: [String] = []

    private init(_ scenario: Scenario) throws {
        self.scenario = scenario
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        listener = try NWListener(using: parameters)
    }

    static func runTests() async throws {
        for scenario in Scenario.allCases {
            let server = try AssemblyAIRealtimeMock(scenario)
            let port = try await server.start()
            let stream = DictateRealtimeStream(adapter: LocalAdapter(port: port))
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
            buffer.frameLength = 4_800
            buffer.floatChannelData![0].initialize(repeating: 0.25, count: 4_800)
            // End before Begin arrives: the full tail must precede both
            // ForceEndpoint and Terminate, and finals alone cannot finish.
            stream.appendTapBuffer(buffer)
            stream.endAudio()
            do {
                let text = try await stream.finish()
                switch scenario {
                case .completed: precondition(text == "Hello there. And more.")
                case .alreadyFinal: precondition(text == "Hello there.")
                case .silence: precondition(text.isEmpty)
                default: preconditionFailure("\(scenario) must fail instead of returning an unconfirmed tail")
                }
            } catch {
                switch scenario {
                case .completed, .alreadyFinal, .silence: throw error
                case .unauthorized:
                    guard case DictateTranscriptionError.unauthorized(.assemblyAIRealtime) = error else { throw error }
                case .timedOut:
                    guard case DictateTranscriptionError.timedOut(.assemblyAIRealtime) = error else { throw error }
                case .unfinishedTail, .disconnected: break
                }
            }
            await server.verifyAndStop()
        }
        print("AssemblyAI Realtime loopback tests passed (tail flush, turns, duplicates, already-final, silence, incomplete tail, disconnect, timeout, auth)")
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
                    self.queue.asyncAfter(deadline: .now() + 0.03) {
                        self.send(["type": "Begin", "id": "loopback"])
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
               let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                if metadata.opcode == .binary {
                    precondition(self.finishCommands.isEmpty, "audio cannot follow a finish command")
                    self.audioBytes += data.count
                    if self.audioBytes == data.count, self.scenario != .silence {
                        self.turn(0, "Hello there.", final: true)
                        // A duplicate final must never duplicate the text.
                        self.turn(0, "Hello there.", final: true)
                    }
                } else if metadata.opcode == .text {
                    let message = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
                    self.handle(message["type"] as! String)
                }
            }
            if error == nil { self.receive() }
        }
    }

    private func handle(_ command: String) {
        finishCommands.append(command)
        switch command {
        case "ForceEndpoint":
            precondition(finishCommands == ["ForceEndpoint"])
            precondition(audioBytes == 4_800 * 2, "all 300 ms must be flushed before endpointing")
            if scenario == .completed {
                turn(1, "And mo", final: false)
                turn(1, "And more.", final: true, formatted: false)
                turn(1, "And more.", final: true)
            } else if scenario == .unfinishedTail {
                turn(1, "An unfinished tail", final: false)
            }
            // alreadyFinal and silence intentionally send no reply.
        case "Terminate":
            precondition(finishCommands == ["ForceEndpoint", "Terminate"])
            switch scenario {
            case .completed, .alreadyFinal, .silence, .unfinishedTail:
                send(["type": "Termination", "audio_duration_seconds": 0.3, "session_duration_seconds": 1])
            case .unauthorized:
                send(["type": "Error", "error_code": 1008, "error": "Unauthorized: Invalid API key"])
            case .disconnected:
                let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
                let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
                connection?.send(content: Data([0x03, 0xe8]), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
            case .timedOut: break
            }
        default: preconditionFailure("unexpected command \(command)")
        }
    }

    private func turn(_ order: Int, _ text: String, final: Bool, formatted: Bool = true) {
        send(["type": "Turn", "turn_order": order, "transcript": text,
              "end_of_turn": final, "turn_is_formatted": formatted])
    }

    private func send(_ message: [String: Any]) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection?.send(content: try! JSONSerialization.data(withJSONObject: message),
                         contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func verifyAndStop() async {
        await withCheckedContinuation { continuation in
            queue.async {
                precondition(self.audioBytes == 9_600)
                precondition(self.finishCommands == ["ForceEndpoint", "Terminate"])
                self.connection?.cancel()
                self.listener.cancel()
                continuation.resume()
            }
        }
    }

    private struct LocalAdapter: DictateRealtimeAdapter {
        let port: UInt16
        private let production = DictateAssemblyAIRealtimeAdapter(apiKey: "loopback-only", dictionary: [])
        var provider: DictateProvider { production.provider }
        var logName: String { "AssemblyAI Realtime test" }
        var modelDescription: String { production.modelDescription }
        var request: URLRequest {
            var request = production.request
            request.url = URL(string: "ws://127.0.0.1:\(port)/v3/ws")!
            return request
        }
        var openingMessages: [DictateRealtimeMessage] { production.openingMessages }
        var waitsForReady: Bool { production.waitsForReady }
        var requiresCompletion: Bool { production.requiresCompletion }
        var minimumChunkBytes: Int { production.minimumChunkBytes }
        var maximumChunkBytes: Int { production.maximumChunkBytes }
        var finishMessage: DictateRealtimeMessage { production.finishMessage }
        var finishMessages: [DictateRealtimeMessage] { production.finishMessages }
        func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage { production.audioMessage(pcm16) }
        func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) { production.parse(payload) }
    }
}
