import AVFoundation
import Foundation
import Network

/// Exercises the real `DictateAssemblyAILiveUpload` engine against a loopback
/// HTTP/1.1 server: chunked framing, `rewrite_mode`, `endAudio()` + `finish()`,
/// `/warm` keep-alive connection reuse on the shared `URLSession`, 120 s live
/// cap refusal (`413 audio_too_large` vs. other `413`), client-side 120 s cap,
/// Sync omitting `rewrite_mode`, and cancellation safety on the shared pool.
final class AssemblyAIDictationLiveMock: @unchecked Sendable {
    enum Mode {
        case ok(responseJSON: String, expectedConfig: String)
        case status(code: Int, body: String)
        case stallUntilClosed
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "Super.Tests.AssemblyAIDictationLiveMock")
    private let lock = NSLock()
    private var mode: Mode
    private var acceptedConnections = 0
    private var handledRequests = 0
    private var activeConnections: [NWConnection] = []

    private init(mode: Mode) throws {
        self.mode = mode
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
    }

    static func runTests() async throws {
        try await testSmartFastAndWarmConnectionReuse()
        try await testEarlyCompletionAndStereo48kHz()
        try await testLiveCapRefusalAndNonCap413()
        try await testClientSide120SecondCap()
        try await testSyncOmitsRewriteMode()
        try await testCancelKeepsSharedSessionHealthy()
        print("AssemblyAI Dictation live-upload loopback tests passed (smart/fast, endAudio, early completion, stereo 48kHz, /warm reuse, 413 cap vs other, 120s client cap, Sync isolation, cancel safety)")
    }

    private static func makePCMBuffer(seconds: Double, sampleRate: Double = 16_000) -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(seconds * sampleRate)
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        buffer.floatChannelData![0].initialize(repeating: 0.1, count: Int(frames))
        return buffer
    }

    private static func testSmartFastAndWarmConnectionReuse() async throws {
        let server = try AssemblyAIDictationLiveMock(mode: .ok(
            responseJSON: #"{"text":"um hello","llm_response":"Hello.","llm_error":null}"#,
            expectedConfig: #"{"sample_rate":16000,"channels":1,"rewrite_mode":"smart","keyterms_prompt":["Super"]}"#
        ))
        let port = try await server.start()
        defer { server.stop() }

        // 1. Warm the shared URLSession against this loopback host.
        var warmRequest = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/warm")!)
        warmRequest.httpMethod = "GET"
        let (warmData, warmResponse) = try await DictateTranscriptionClient.session.data(for: warmRequest)
        precondition((warmResponse as? HTTPURLResponse)?.statusCode == 200)
        precondition(String(decoding: warmData, as: UTF8.self).contains("toasty"))

        // 2. Run a smart live upload with endAudio() called before finish().
        let target = DictateLiveUploadTarget(
            provider: .assemblyAI,
            endpoint: URL(string: "http://127.0.0.1:\(port)/v1/transcribe/live")!,
            requestTimeout: 15,
            extraHeaders: [:]
        )
        let smart = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: target,
            keyterms: ["Super"],
            rewriteMode: .smart
        )!
        smart.appendTapBuffer(makePCMBuffer(seconds: 0.1))
        smart.endAudio()
        let smartText = try await smart.finish()
        precondition(smartText == "Hello.", "Smart live upload must return llm_response")
        precondition(!smart.didExceedLiveCap, "Successful live upload must not set didExceedLiveCap")

        // 3. Run a fast live upload calling finish() directly (no endAudio()) on the same server.
        server.setMode(.ok(
            responseJSON: #"{"text":"fast text","llm_response":"Fast text.","llm_error":null}"#,
            expectedConfig: #"{"sample_rate":16000,"channels":1,"rewrite_mode":"fast"}"#
        ))
        let fast = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: target,
            keyterms: [],
            rewriteMode: .fast
        )!
        fast.appendTapBuffer(makePCMBuffer(seconds: 0.1))
        let fastText = try await fast.finish()
        precondition(fastText == "Fast text.", "Fast live upload must return llm_response")
        precondition(server.requestCount == 3, "Expected warm + smart + fast requests")
        precondition(
            server.connectionCount == 1,
            "Live uploads must reuse the /warm keep-alive connection on the shared session (connections=\(server.connectionCount))"
        )
    }

    private static func testEarlyCompletionAndStereo48kHz() async throws {
        let server = try AssemblyAIDictationLiveMock(mode: .ok(
            responseJSON: #"{"text":"um stereo","llm_response":"Stereo.","llm_error":null}"#,
            expectedConfig: #"{"sample_rate":16000,"channels":1,"rewrite_mode":"smart"}"#
        ))
        let port = try await server.start()
        defer { server.stop() }

        let target = DictateLiveUploadTarget(
            provider: .assemblyAI,
            endpoint: URL(string: "http://127.0.0.1:\(port)/v1/transcribe/live")!,
            requestTimeout: 15,
            extraHeaders: [:]
        )
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            channels: 2,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        buffer.frameLength = 4_800
        buffer.floatChannelData![0].initialize(repeating: 0.2, count: 4_800)
        buffer.floatChannelData![1].initialize(repeating: 0.2, count: 4_800)

        let upload = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: target,
            rewriteMode: .smart
        )!
        upload.appendTapBuffer(buffer)
        upload.endAudio()
        // Wait until the server has already answered before finish() is called,
        // verifying that endAudio() overlaps server work with WAV preparation.
        for _ in 0..<50 where server.requestCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(
            server.requestCount == 1,
            "endAudio() must flush EOF and let the server finish before finish() is called"
        )
        try await Task.sleep(for: .milliseconds(15))
        let text = try await upload.finish()
        precondition(text == "Stereo.", "finish() must return an already-settled response")
    }

    private static func testLiveCapRefusalAndNonCap413() async throws {
        // 413 with error_code == "audio_too_large" -> didExceedLiveCap == true.
        let capServer = try AssemblyAIDictationLiveMock(mode: .status(
            code: 413,
            body: #"{"error":"Audio exceeds 120 seconds","error_code":"audio_too_large"}"#
        ))
        let capPort = try await capServer.start()
        defer { capServer.stop() }
        let capTarget = DictateLiveUploadTarget(
            provider: .assemblyAI,
            endpoint: URL(string: "http://127.0.0.1:\(capPort)/v1/transcribe/live")!,
            requestTimeout: 15,
            extraHeaders: [:]
        )
        let capUpload = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: capTarget,
            rewriteMode: .smart
        )!
        capUpload.appendTapBuffer(makePCMBuffer(seconds: 0.1))
        capUpload.endAudio()
        do {
            _ = try await capUpload.finish()
            preconditionFailure("413 audio_too_large must fail live upload")
        } catch DictateTranscriptionError.recordingTooLarge(.assemblyAI) {
            precondition(
                capUpload.didExceedLiveCap,
                "413 audio_too_large must mark didExceedLiveCap for /v1/transcribe fallback"
            )
        }

        // 413 with any other body -> didExceedLiveCap == false.
        let otherServer = try AssemblyAIDictationLiveMock(mode: .status(
            code: 413,
            body: #"{"error":"Payload too large","error_code":"payload_too_large"}"#
        ))
        let otherPort = try await otherServer.start()
        defer { otherServer.stop() }
        let otherTarget = DictateLiveUploadTarget(
            provider: .assemblyAI,
            endpoint: URL(string: "http://127.0.0.1:\(otherPort)/v1/transcribe/live")!,
            requestTimeout: 15,
            extraHeaders: [:]
        )
        let otherUpload = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: otherTarget,
            rewriteMode: .smart
        )!
        otherUpload.appendTapBuffer(makePCMBuffer(seconds: 0.1))
        otherUpload.endAudio()
        do {
            _ = try await otherUpload.finish()
            preconditionFailure("Non-cap 413 must fail live upload")
        } catch DictateTranscriptionError.recordingTooLarge(.assemblyAI) {
            precondition(
                !otherUpload.didExceedLiveCap,
                "A 413 without audio_too_large must NOT mark didExceedLiveCap"
            )
        }
    }

    private static func testClientSide120SecondCap() async throws {
        let server = try AssemblyAIDictationLiveMock(mode: .stallUntilClosed)
        let port = try await server.start()
        defer { server.stop() }

        let target = DictateLiveUploadTarget(
            provider: .assemblyAI,
            endpoint: URL(string: "http://127.0.0.1:\(port)/v1/transcribe/live")!,
            requestTimeout: 15,
            extraHeaders: [:]
        )
        let upload = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: target,
            rewriteMode: .smart
        )!
        // Stream 121 seconds in 2.5-second chunks (40,000 frames <= 48,000 chunk limit).
        let chunk = makePCMBuffer(seconds: 2.5)
        for _ in 0..<49 {
            upload.appendTapBuffer(chunk)
        }
        // Calling finish() while the worker queue is still draining must never
        // surface CancellationError instead of recordingTooLarge.
        do {
            _ = try await upload.finish()
            preconditionFailure("Exceeding 120 s must fail live upload with recordingTooLarge")
        } catch DictateTranscriptionError.recordingTooLarge(.assemblyAI) {
            precondition(
                upload.didExceedLiveCap,
                "Exceeding 120 s locally must mark didExceedLiveCap for /v1/transcribe fallback"
            )
        }
    }

    private static func testSyncOmitsRewriteMode() async throws {
        let server = try AssemblyAIDictationLiveMock(mode: .ok(
            responseJSON: #"{"text":"verbatim sync"}"#,
            expectedConfig: #"{"sample_rate":16000,"channels":1}"#
        ))
        let port = try await server.start()
        defer { server.stop() }

        let target = DictateLiveUploadTarget(
            provider: .assemblyAISync,
            endpoint: URL(string: "http://127.0.0.1:\(port)/transcribe")!,
            requestTimeout: 15,
            extraHeaders: [DictateAssemblyAISync.modelHeaderField: DictateAssemblyAISync.modelHeaderValue]
        )
        let upload = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: target,
            keyterms: [],
            rewriteMode: .fast
        )!
        upload.appendTapBuffer(makePCMBuffer(seconds: 0.1))
        upload.endAudio()
        let text = try await upload.finish()
        precondition(text == "verbatim sync", "Sync live upload must decode verbatim text")
    }

    private static func testCancelKeepsSharedSessionHealthy() async throws {
        let server = try AssemblyAIDictationLiveMock(mode: .stallUntilClosed)
        let port = try await server.start()
        defer { server.stop() }

        let target = DictateLiveUploadTarget(
            provider: .assemblyAI,
            endpoint: URL(string: "http://127.0.0.1:\(port)/v1/transcribe/live")!,
            requestTimeout: 15,
            extraHeaders: [:]
        )
        let cancelled = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: target,
            rewriteMode: .smart
        )!
        cancelled.appendTapBuffer(makePCMBuffer(seconds: 0.1))
        cancelled.cancel()
        do {
            _ = try await cancelled.finish()
            preconditionFailure("Cancelled upload must throw CancellationError")
        } catch is CancellationError {
            // Expected.
        }

        // Next request on the same shared URLSession must succeed.
        server.setMode(.ok(
            responseJSON: #"{"text":"after cancel","llm_response":"After cancel.","llm_error":null}"#,
            expectedConfig: #"{"sample_rate":16000,"channels":1,"rewrite_mode":"smart"}"#
        ))
        let next = DictateAssemblyAILiveUpload.start(
            apiKey: "loopback-key",
            target: target,
            rewriteMode: .smart
        )!
        next.appendTapBuffer(makePCMBuffer(seconds: 0.1))
        next.endAudio()
        let text = try await next.finish()
        precondition(text == "After cancel.", "Cancelling one live upload must not disrupt the shared session")
    }

    private var connectionCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return acceptedConnections
    }

    private var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return handledRequests
    }

    private func setMode(_ mode: Mode) {
        lock.lock()
        self.mode = mode
        lock.unlock()
    }

    private func currentMode() -> Mode {
        lock.lock()
        defer { lock.unlock() }
        return mode
    }

    private func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.lock.lock()
                self.acceptedConnections += 1
                self.activeConnections.append(connection)
                self.lock.unlock()
                let state = ConnectionBuffer()
                connection.stateUpdateHandler = { [weak self] connState in
                    if case .ready = connState {
                        self?.readNext(on: connection, state: state)
                    }
                }
                connection.start(queue: self.queue)
            }
            listener.start(queue: queue)
        }
    }

    private func stop() {
        queue.sync {
            listener.cancel()
            lock.lock()
            let conns = activeConnections
            activeConnections.removeAll()
            lock.unlock()
            for conn in conns { conn.cancel() }
        }
    }

    private final class ConnectionBuffer {
        var buffer = Data()
    }

    private func readNext(on connection: NWConnection, state: ConnectionBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                state.buffer.append(data)
            }
            while let parsed = Self.extractRequest(from: &state.buffer) {
                self.handle(parsed, on: connection)
            }
            if error == nil && !isComplete {
                self.readNext(on: connection, state: state)
            }
        }
    }

    private struct ParsedRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private static func extractRequest(from buffer: inout Data) -> ParsedRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = buffer.range(of: separator) else { return nil }
        let headerText = String(decoding: buffer[..<headerRange.lowerBound], as: UTF8.self)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }
        let bodyStart = headerRange.upperBound
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            guard let (decoded, endIndex) = decodeChunked(buffer, from: bodyStart) else {
                return nil
            }
            buffer.removeSubrange(..<endIndex)
            return ParsedRequest(method: method, path: path, headers: headers, body: decoded)
        }
        let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
        guard buffer.count - bodyStart >= contentLength else { return nil }
        let bodyEnd = bodyStart + contentLength
        let body = Data(buffer[bodyStart..<bodyEnd])
        buffer.removeSubrange(..<bodyEnd)
        return ParsedRequest(method: method, path: path, headers: headers, body: body)
    }

    private static func decodeChunked(_ data: Data, from start: Int) -> (Data, Int)? {
        var cursor = start
        var out = Data()
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineRange = data.range(of: crlf, in: cursor..<data.endIndex) else {
                return nil
            }
            let sizeString = String(decoding: data[cursor..<lineRange.lowerBound], as: UTF8.self)
                .split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizeString, radix: 16) else { return nil }
            cursor = lineRange.upperBound
            if size == 0 {
                // Consume trailing CRLF (no trailers).
                guard cursor + 2 <= data.endIndex else { return nil }
                return (out, cursor + 2)
            }
            guard cursor + size + 2 <= data.endIndex else { return nil }
            out.append(data[cursor..<(cursor + size)])
            cursor += size + 2
        }
    }

    private func handle(_ request: ParsedRequest, on connection: NWConnection) {
        lock.lock()
        handledRequests += 1
        lock.unlock()
        if request.method == "GET" && request.path == "/warm" {
            sendHTTP(status: 200, body: #"{"warm":"toasty"}"#, keepAlive: true, on: connection)
            return
        }
        switch currentMode() {
        case let .ok(responseJSON, expectedConfig):
            precondition(request.headers["authorization"] == "loopback-key", "Authorization header must carry raw API key")
            let bodyString = String(decoding: request.body, as: UTF8.self)
            let configRange = bodyString.range(of: expectedConfig)
            let audioRange = bodyString.range(of: #"name="audio""#)
            precondition(configRange != nil, "Live upload config mismatch; expected \(expectedConfig), got prefix: \(bodyString.prefix(300))")
            precondition(audioRange != nil && configRange!.upperBound < audioRange!.lowerBound, "Config part must precede audio part")
            sendHTTP(status: 200, body: responseJSON, keepAlive: true, on: connection)
        case let .status(code, body):
            sendHTTP(status: code, body: body, keepAlive: false, on: connection)
        case .stallUntilClosed:
            break
        }
    }

    private func sendHTTP(status: Int, body: String, keepAlive: Bool, on connection: NWConnection) {
        let bodyData = Data(body.utf8)
        let reason = status == 200 ? "OK" : (status == 413 ? "Payload Too Large" : "Error")
        let header = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: application/json",
            "Content-Length: \(bodyData.count)",
            "Connection: \(keepAlive ? "keep-alive" : "close")",
            "",
            "",
        ].joined(separator: "\r\n")
        var payload = Data(header.utf8)
        payload.append(bodyData)
        connection.send(content: payload, completion: .contentProcessed { _ in
            if !keepAlive {
                connection.cancel()
            }
        })
    }
}
