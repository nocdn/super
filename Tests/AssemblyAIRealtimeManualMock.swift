import AVFoundation
import Foundation
import Network

/// Exercises manual endpoint matching and the lifetime of detached cleanup.
/// Uses only loopback audio; never opens preferences or Keychain.
final class AssemblyAIRealtimeManualMock: @unchecked Sendable {
    private enum Scenario: CaseIterable {
        case final, silence, checkpoint, cleanupTimeout
        case releaseOverlap, emptyReleaseTail, resumedAfterRelease, cancelledDuringRelease
    }
    private let scenario: Scenario
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Super.Tests.AssemblyAIRealtimeManualMock")
    private var connection: NWConnection?
    private var audioBytes = 0
    private var endpoints = 0
    private var terminations = 0
    private var acknowledged = false
    private var closed = false
    private var endpointWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?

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
        testEndpointMatching()
        for scenario in Scenario.allCases {
            let server = try Self(scenario)
            let port = try await server.start()
            var stream: DictateRealtimeStream? = DictateRealtimeStream(adapter: LocalAdapter(port: port))
            var frames = scenario == .checkpoint ? DictateAssemblyAIRealtime.checkpointSamples + 4_800 : 4_800
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
            let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
            audio.frameLength = AVAudioFrameCount(frames)
            audio.floatChannelData![0].initialize(repeating: 0.25, count: frames)
            stream!.appendTapBuffer(audio)
            switch scenario {
            case .releaseOverlap, .emptyReleaseTail, .resumedAfterRelease, .cancelledDuringRelease:
                stream!.beginReleaseGrace()
                await server.waitForEndpoint(1)
                if scenario == .cancelledDuringRelease {
                    stream!.cancel()
                    do {
                        _ = try await stream!.finish()
                        preconditionFailure("A cancelled release must never paste")
                    } catch is CancellationError {}
                    stream = nil
                    try await Task.sleep(for: .milliseconds(100))
                    await server.verifyAndStop(expectedBytes: frames * 2)
                    continue
                }
                if scenario == .resumedAfterRelease { stream!.cancelReleaseGrace() }
                if scenario != .emptyReleaseTail {
                    // Include a sub-chunk tail after the early endpoint.
                    // A hands-free continuation carries more speech too.
                    let count: AVAudioFrameCount = scenario == .resumedAfterRelease ? 4_000 : 800
                    let tail = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
                    tail.frameLength = count
                    tail.floatChannelData![0].initialize(repeating: 0.25, count: Int(count))
                    stream!.appendTapBuffer(tail)
                    frames += Int(count)
                }
            case .final:
                // If the socket isn't ready until after grace ends, skip
                // the unsent checkpoint and finish with a single endpoint.
                stream!.beginReleaseGrace()
            default: break
            }
            // Flush before Begin; the final must still follow every sample.
            let result = try await stream!.finish()
            precondition(result == (scenario == .silence ? "" : "Hello there. And more."))
            await server.verifyBeforeAcknowledgement()
            stream!.cancel() // Controller teardown must leave cleanup alive.
            stream = nil
            try await Task.sleep(for: .milliseconds(scenario == .cleanupTimeout ? 3_400 : 1_200))
            await server.verifyAndStop(expectedBytes: frames * 2)
        }
        print("AssemblyAI manual loopback tests passed (release overlap, grace tail, hands-free continuation, cancellation, delayed checkpoints, detached cleanup)")
    }

    private static func testEndpointMatching() {
        func adapter() -> DictateAssemblyAIRealtimeAdapter {
            .init(apiKey: "test-only", dictionary: [], modelID: DictateAssemblyAIRealtime.agentModelID)
        }
        func turn(_ order: Int, _ text: String, final: Bool = true, adapter: DictateAssemblyAIRealtimeAdapter) -> DictateRealtimeEvent {
            let data = try! JSONSerialization.data(withJSONObject: ["type": "Turn", "turn_order": order,
                "transcript": text, "end_of_turn": final, "turn_is_formatted": true])
            return adapter.parse(data).event
        }
        let manual = adapter()
        precondition(manual.supportsReleaseCheckpoint)
        let balanced = DictateAssemblyAIRealtimeAdapter(apiKey: "test-only", dictionary: [])
        precondition(!balanced.supportsReleaseCheckpoint && balanced.releaseCheckpointMessage() == nil)
        let query = URLComponents(url: manual.request.url!, resolvingAgainstBaseURL: false)!.queryItems!
        precondition(query.contains(URLQueryItem(name: "mode", value: "manual")))
        precondition(query.contains(URLQueryItem(name: "max_turn_silence", value: "60000")))
        if case .failed = manual.parse(Data(#"{"type":"Begin"}"#.utf8)).event {} else {
            preconditionFailure("Manual mode must be confirmed before audio flows")
        }
        // A checkpoint's delayed final cannot answer the key-up endpoint.
        precondition(manual.audioMessages(Data(count: DictateAssemblyAIRealtime.checkpointSamples * 2)).count == 2)
        manual.willFinish()
        precondition(turn(0, "First.", adapter: manual) == .text(" First.", isFinal: true))
        precondition(turn(0, "First!", adapter: manual) == .ignored)
        precondition(turn(1, "Last.", adapter: manual) == .completed("First! Last."))
        precondition(manual.cleanupMessage == DictateAssemblyAIRealtime.terminate)

        let unsolicited = adapter()
        _ = turn(0, "Automatic final.", adapter: unsolicited)
        precondition(unsolicited.releaseCheckpointMessage() == nil, "Ambiguous sessions keep the safe termination fence")
        unsolicited.willFinish()
        precondition(unsolicited.finishMessages == [DictateAssemblyAIRealtime.forceEndpoint, DictateAssemblyAIRealtime.terminate])
        precondition(turn(1, "Tail.", adapter: unsolicited) == .text(" Tail.", isFinal: true))
        precondition(unsolicited.parse(Data(#"{"type":"Termination"}"#.utf8)).event == .completed("Automatic final. Tail."))

        let pending = adapter()
        _ = turn(1, "Unconfirmed tail", final: false, adapter: pending)
        pending.willFinish()
        if case .failed = turn(0, "Earlier.", adapter: pending) {} else {
            preconditionFailure("An outstanding partial must force a recording retry")
        }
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
                        self.send(["type": "Begin", "id": "manual-loopback", "configuration": [
                            "model": DictateAssemblyAIRealtime.agentModelID, "mode": "manual"]])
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
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if metadata?.opcode == .close || error != nil { self.closed = true; return }
            if let data, metadata?.opcode == .binary {
                precondition(self.terminations == 0)
                precondition(data.count >= DictateAssemblyAIRealtime.minimumAudioBytes)
                // Fixtures contain only nonzero PCM samples. Ignore the
                // legal-size silence padding when checking captured bytes.
                for index in stride(from: 0, to: data.count, by: 2) {
                    if data[index] != 0 || data[index + 1] != 0 { self.audioBytes += 2 }
                }
            } else if let data, metadata?.opcode == .text {
                let message = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
                self.handle(message["type"] as! String)
            }
            self.receive()
        }
    }

    private func handle(_ command: String) {
        switch command {
        case "ForceEndpoint":
            endpoints += 1
            if let waiter = endpointWaiter, endpoints >= waiter.count {
                endpointWaiter = nil
                waiter.continuation.resume()
            }
            switch scenario {
            case .releaseOverlap, .emptyReleaseTail, .resumedAfterRelease, .cancelledDuringRelease:
                if endpoints == 1 {
                    // The converter may retain a small tail until capture
                    // ends. That tail must travel before the real finish.
                    precondition(audioBytes > 0 && audioBytes <= 9_600)
                    if scenario != .releaseOverlap {
                        turn(0, scenario == .emptyReleaseTail ? "Hello there. And more." : "Hello there.")
                    }
                    return
                }
                precondition(endpoints == 2)
                let extraFrames = scenario == .emptyReleaseTail ? 0 : (scenario == .resumedAfterRelease ? 4_000 : 800)
                precondition(audioBytes == (4_800 + extraFrames) * 2, "Every buffer after release must precede the final endpoint")
                if scenario == .releaseOverlap {
                    // The earlier final arrives after the real finish was
                    // sent. It cannot resolve the stream by itself.
                    turn(0, "Hello there.")
                    queue.asyncAfter(deadline: .now() + 0.08) { self.turn(1, "And more.") }
                } else {
                    turn(1, scenario == .emptyReleaseTail ? "" : "And more.")
                }
                return
            default: break
            }
            if scenario == .checkpoint, endpoints == 1 {
                precondition(audioBytes == DictateAssemblyAIRealtime.checkpointSamples * 2)
                // Hold this reply until after the release endpoint arrives.
                return
            }
            if scenario == .checkpoint {
                precondition(endpoints == 2 && audioBytes == (DictateAssemblyAIRealtime.checkpointSamples + 4_800) * 2)
                turn(0, "Hello there.")
                turn(0, "Hello there.")
                queue.asyncAfter(deadline: .now() + 0.08) { self.turn(1, "And more.") }
            } else {
                precondition(endpoints == 1 && audioBytes == 9_600)
                turn(0, scenario == .silence ? "" : "Hello there. And more.")
            }
        case "Terminate":
            terminations += 1
            precondition(terminations == 1)
            if scenario != .cleanupTimeout {
                queue.asyncAfter(deadline: .now() + 1) {
                    self.acknowledged = true
                    self.send(["type": "Termination"])
                }
            }
        default: preconditionFailure("Unexpected manual command \(command)")
        }
    }

    private func turn(_ order: Int, _ text: String) {
        send(["type": "Turn", "turn_order": order, "transcript": text,
              "end_of_turn": true, "turn_is_formatted": true])
    }

    private func send(_ message: [String: Any]) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        connection?.send(content: try! JSONSerialization.data(withJSONObject: message), contentContext: context,
                         isComplete: true, completion: .contentProcessed { _ in })
    }

    private func verifyBeforeAcknowledgement() async {
        await withCheckedContinuation { continuation in
            queue.async { precondition(!self.acknowledged, "Text must return before termination acknowledgement"); continuation.resume() }
        }
    }

    private func waitForEndpoint(_ count: Int) async {
        await withCheckedContinuation { continuation in
            queue.async {
                if self.endpoints >= count { continuation.resume(); return }
                precondition(self.endpointWaiter == nil)
                self.endpointWaiter = (count, continuation)
                self.queue.asyncAfter(deadline: .now() + 3) {
                    precondition(self.endpoints >= count, "Release checkpoint must arrive before capture ends")
                }
            }
        }
    }

    private func verifyAndStop(expectedBytes: Int) async {
        await withCheckedContinuation { continuation in
            queue.async {
                let cancelled = self.scenario == .cancelledDuringRelease
                precondition(cancelled ? (0 < self.audioBytes && self.audioBytes <= expectedBytes) : self.audioBytes == expectedBytes)
                precondition(self.terminations == (cancelled ? 0 : 1))
                precondition(self.closed, "Detached cleanup must close even when the server never acknowledges")
                precondition(self.acknowledged == (self.scenario != .cleanupTimeout && !cancelled))
                self.connection?.cancel()
                self.listener.cancel()
                continuation.resume()
            }
        }
    }

    private struct LocalAdapter: DictateRealtimeAdapter {
        let port: UInt16
        private let production = DictateAssemblyAIRealtimeAdapter(apiKey: "loopback-only", dictionary: [], modelID: DictateAssemblyAIRealtime.agentModelID)
        var provider: DictateProvider { production.provider }
        var logName: String { "AssemblyAI Manual test" }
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
        var cleanupMessage: DictateRealtimeMessage? { production.cleanupMessage }
        var supportsReleaseCheckpoint: Bool { production.supportsReleaseCheckpoint }
        func releaseCheckpointMessage() -> DictateRealtimeMessage? { production.releaseCheckpointMessage() }
        func willFinish() { production.willFinish() }
        func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage { production.audioMessage(pcm16) }
        func audioMessages(_ pcm16: Data) -> [DictateRealtimeMessage] { production.audioMessages(pcm16) }
        func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) { production.parse(payload) }
    }
}
