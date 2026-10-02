@preconcurrency import AVFoundation
import Foundation

/// Chunked-upload session for the AssemblyAI Dictation API.
///
/// The endpoint transcribes audio as it arrives, so instead of waiting for
/// key-up and POSTing one finished WAV, this session opens the POST when
/// capture starts and streams 16 kHz mono Int16 PCM while the user speaks.
/// The server still answers once, at the end, but most of the transcription
/// has already happened by then.
///
/// Bodies cannot be replayed, so any live failure falls back to the regular
/// single-POST transcription of the finished WAV (see DictateController).
/// Only the tap thread touches `appendTapBuffer`; conversion, stream writes
/// and teardown all happen on the private worker queue or under the lock.
///
/// The upload runs on its own session: `uploadTask(withStreamedRequest:)` is
/// the only API that truly streams a request body, and it needs a delegate.
/// Sharing the warmup pool would be nice, but the handshake overlaps the
/// recording anyway, so a fresh connection costs nothing on the critical
/// path after key-up.
/// Target selects the endpoint. Both endpoints take the same streamed
/// framing: the config part first (PCM needs its sample rate declared),
/// then raw audio. Verified against Sync directly: config-first PCM is
/// accepted and transcribed incrementally, and part order is insignificant.
nonisolated struct DictateLiveUploadTarget: Sendable {
    let provider: DictateProvider
    let endpoint: URL
    let requestTimeout: TimeInterval
    let extraHeaders: [String: String]

    static let assemblyAIDictation = DictateLiveUploadTarget(
        provider: .assemblyAI,
        endpoint: URL(
            string: "https://dictation.assemblyai.com/v1/transcribe/live"
        )!,
        requestTimeout: 90,
        extraHeaders: [:]
    )

    static let assemblyAISync = DictateLiveUploadTarget(
        provider: .assemblyAISync,
        endpoint: DictateAssemblyAISync.endpoint,
        requestTimeout: DictateAssemblyAISync.requestTimeout,
        extraHeaders: [
            DictateAssemblyAISync.modelHeaderField:
                DictateAssemblyAISync.modelHeaderValue
        ]
    )
}

nonisolated final class DictateAssemblyAILiveUpload: @unchecked Sendable {
    static let sampleRate = 16_000.0
    static let channelCount = 1
    static let maximumStreamedDuration: TimeInterval = 120
    static var maximumStreamedSamples: Int {
        Int(maximumStreamedDuration * sampleRate)
    }

    private static let overallTimeout: Duration = .seconds(100)
    private static let maximumResponseBytes = 2_000_000
    private static let streamBufferSize = 128 * 1024
    private static let inputChunkCapacity = 48_000
    private static let conversionCallLimit = 64

    /// Starts a live session and its upload immediately. Returns nil for a
    /// missing API key so the caller can use single POST. The tap format is
    /// bound lazily from the first buffer (capture already guarantees
    /// Float32 at a supported rate); an unusable format fails the session,
    /// which falls back to single POST.
    static func start(
        apiKey: String,
        target: DictateLiveUploadTarget = .assemblyAIDictation,
        keyterms: [String] = []
    ) -> DictateAssemblyAILiveUpload? {
        guard !apiKey.isEmpty,
              apiKey.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }),
              apiKey.count <= 8_192 else {
            return nil
        }
        return DictateAssemblyAILiveUpload(
            apiKey: apiKey,
            target: target,
            keyterms: keyterms,
            boundary: "Super-Dictate-Live-\(UUID().uuidString)"
        )
    }

    static func isSupportedSourceFormat(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32
            && format.channelCount >= 1
            && format.sampleRate.isFinite
            && DictateAudioAccumulator.supportsCaptureSampleRate(
                format.sampleRate
            )
    }

    /// `{"sample_rate":16000,"channels":1}` — no spaces, byte-exact on wire —
    /// plus `keyterms_prompt` when the dictionary has terms.
    static func configJSONData(keyterms: [String] = []) -> Data {
        Data(DictateTranscriptionClient.assemblyAIConfigJSON(
            leading: #""sample_rate":16000,"channels":1"#,
            keyterms: keyterms
        ).utf8)
    }

    static func multipartPrefix(
        configJSON: Data,
        boundary: String
    ) -> Data {
        let header = [
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"config\"\r\n",
            "Content-Type: application/json\r\n",
            "\r\n",
        ].joined()
        let audioHeader = [
            "\r\n",
            "--\(boundary)\r\n",
            "Content-Disposition: form-data; name=\"audio\"; filename=\"audio.pcm\"\r\n",
            "Content-Type: audio/pcm\r\n",
            "\r\n",
        ].joined()
        var prefix = Data(header.utf8)
        prefix.append(configJSON)
        prefix.append(Data(audioHeader.utf8))
        return prefix
    }

    static func multipartSuffix(boundary: String) -> Data {
        Data("\r\n--\(boundary)--\r\n".utf8)
    }

    /// Float32 in [-1, 1] to little-endian Int16. Non-finite samples become
    /// silence rather than failing the whole upload.
    static func appendInt16LE(
        _ samples: UnsafeBufferPointer<Float>,
        to data: inout Data
    ) {
        if data.count <= Int.max - samples.count * 2 {
            data.reserveCapacity(data.count + samples.count * 2)
        }
        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            let clamped = min(1.0, max(-1.0, finite))
            let quantized = Int16((clamped * 32767.0).rounded())
            withUnsafeBytes(of: quantized.littleEndian) {
                data.append(contentsOf: $0)
            }
        }
    }

    private let boundary: String
    private let target: DictateLiveUploadTarget
    private let worker: DispatchQueue
    private let lock = NSLock()
    private let inputStream: InputStream
    private let outputStream: OutputStream
    private var session: URLSession?
    private var outcome: Result<Data, any Error>?
    private var waiter: CheckedContinuation<Data, any Error>?
    private var boundFormat: AVAudioFormat?
    private var pendingFloat = Data()
    private var pendingFrameCount = 0
    private var finishing = false
    private var terminalError: (any Error)?
    private var convertedSampleCount = 0

    // Worker queue only.
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioPCMBuffer?
    private var converterOutput: AVAudioPCMBuffer?
    private var converterSourceFormat: AVAudioFormat?

    private var provider: DictateProvider { target.provider }

    private init?(
        apiKey: String,
        target: DictateLiveUploadTarget,
        keyterms: [String],
        boundary: String
    ) {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(
            withBufferSize: Self.streamBufferSize,
            inputStream: &input,
            outputStream: &output
        )
        guard let input, let output else { return nil }
        self.boundary = boundary
        self.target = target
        worker = DispatchQueue(
            label: "bartoszbak.org.Super.DictateAssemblyAILiveUpload",
            qos: .userInitiated
        )
        inputStream = input
        outputStream = output

        // No Content-Length: the streamed task sends the body chunked and
        // reads the bound stream while the delegate below awaits the reply.
        var request = URLRequest(
            url: target.endpoint,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: target.requestTimeout
        )
        request.httpMethod = "POST"
        request.httpBodyStream = input
        request.setValue(apiKey, forHTTPHeaderField: "Authorization")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (field, value) in target.extraHeaders {
            request.setValue(value, forHTTPHeaderField: field)
        }

        let delegate = LiveUploadDelegate(
            owner: self,
            provider: provider,
            phase: provider == .assemblyAI ? "transcription-live" : "sync-live"
        )
        let session = URLSession(
            configuration: DictateURLSessionFactory.makeConfiguration(),
            delegate: delegate,
            delegateQueue: nil
        )
        self.session = session
        // The output side is ours to write. The input side must stay
        // unopened: URLSession opens and schedules its body streams itself,
        // and a pre-opened bound input is never drained (silent hang).
        outputStream.open()
        session.uploadTask(withStreamedRequest: request).resume()
        worker.async { [weak self] in
            self?.writeData(Self.multipartPrefix(
                configJSON: Self.configJSONData(keyterms: keyterms),
                boundary: boundary
            ))
        }
    }

    deinit {
        cancel()
    }

    var streamedDuration: TimeInterval {
        lock.lock()
        let count = convertedSampleCount
        lock.unlock()
        return Double(count) / Self.sampleRate
    }

    /// Realtime audio thread: copy only, never convert or block on network.
    /// The first buffer binds the converter format.
    func appendTapBuffer(_ buffer: AVAudioPCMBuffer) {
        let format = buffer.format
        guard format.sampleRate.isFinite,
              format.sampleRate > 0,
              format.channelCount >= 1,
              format.commonFormat == .pcmFormatFloat32,
              buffer.frameLength > 0,
              let channels = buffer.floatChannelData else {
            return
        }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)
        lock.lock()
        if boundFormat == nil {
            if Self.isSupportedSourceFormat(format) {
                boundFormat = format
            } else {
                terminalError = terminalError
                    ?? DictateAudioProcessorError.conversionFailed(
                        "The live upload tap format is unsupported."
                    )
                lock.unlock()
                return
            }
        }
        let usable = terminalError == nil && !finishing
        if usable {
            if channelCount == 1, !format.isInterleaved {
                pendingFloat.append(
                    UnsafeRawPointer(channels[0]).assumingMemoryBound(
                        to: UInt8.self
                    ),
                    count: frames * MemoryLayout<Float>.size
                )
            } else {
                appendDownmixed(
                    channels: channels,
                    frames: frames,
                    channelCount: channelCount,
                    interleaved: format.isInterleaved,
                    stride: max(1, Int(buffer.stride))
                )
            }
            pendingFrameCount += frames
        }
        lock.unlock()
        if usable {
            worker.async { [weak self] in self?.drainPending() }
        }
    }

    private func appendDownmixed(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        frames: Int,
        channelCount: Int,
        interleaved: Bool,
        stride: Int
    ) {
        let scale = 1 / Float(channelCount)
        pendingFloat.reserveCapacity(
            pendingFloat.count + frames * MemoryLayout<Float>.size
        )
        for frame in 0..<frames {
            var sum: Float = 0
            if interleaved {
                let base = frame * stride
                for channel in 0..<channelCount {
                    let sample = channels[0][base + channel]
                    sum += sample.isFinite ? sample : 0
                }
            } else {
                for channel in 0..<channelCount {
                    let sample = channels[channel][frame]
                    sum += sample.isFinite ? sample : 0
                }
            }
            var mono = sum * scale
            withUnsafeBytes(of: &mono) {
                pendingFloat.append(contentsOf: $0)
            }
        }
    }

    /// Finalizes the stream and awaits the single JSON response.
    func finish() async throws -> String {
        try beginFinish()
        let provider = self.provider
        worker.async { [weak self] in self?.drainPending() }
        do {
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { [weak self] in
                    guard let self else { throw CancellationError() }
                    let data = try await self.responseData()
                    return try self.finalizedTranscript(from: data)
                }
                group.addTask { [weak self] in
                    try await Task.sleep(for: Self.overallTimeout)
                    self?.fail(
                        DictateTranscriptionError.timedOut(provider)
                    )
                    throw DictateTranscriptionError.timedOut(provider)
                }
                guard let result = try await group.next() else {
                    throw CancellationError()
                }
                group.cancelAll()
                return result
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw mapStreamError(error)
        }
    }

    private func beginFinish() throws {
        lock.lock()
        defer { lock.unlock() }
        if let terminalError {
            throw terminalError
        }
        if case let .failure(error)? = outcome {
            throw error
        }
        finishing = true
    }

    private func responseData() async throws -> Data {
        if let settled = settledOutcome() {
            return try settled.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let settled = outcome {
                lock.unlock()
                continuation.resume(with: settled)
                return
            }
            waiter = continuation
            lock.unlock()
        }
    }

    private func settledOutcome() -> Result<Data, any Error>? {
        lock.lock()
        defer { lock.unlock() }
        return outcome
    }

    func cancel() {
        fail(CancellationError())
    }

    fileprivate func complete(with result: Result<Data, any Error>) {
        lock.lock()
        if outcome == nil {
            outcome = result
        }
        if terminalError == nil,
           case let .failure(error) = result {
            terminalError = error
        }
        let continuation = waiter
        waiter = nil
        let session = session
        lock.unlock()
        if let continuation {
            continuation.resume(with: result)
        }
        if case .success = result {
            session?.finishTasksAndInvalidate()
        }
    }

    private func fail(_ error: any Error) {
        lock.lock()
        if terminalError == nil {
            terminalError = error
        }
        let session = session
        self.session = nil
        let continuation = waiter
        waiter = nil
        let outcomeAlreadySet = outcome != nil
        lock.unlock()
        session?.invalidateAndCancel()
        outputStream.close()
        inputStream.close()
        if let continuation, !outcomeAlreadySet {
            continuation.resume(throwing: error)
        }
    }

    // MARK: - Worker queue

    private func drainPending() {
        while true {
            lock.lock()
            if terminalError != nil {
                lock.unlock()
                return
            }
            var chunk = Data()
            swap(&chunk, &pendingFloat)
            pendingFrameCount = 0
            let format = boundFormat
            let shouldFinalize = finishing
            lock.unlock()

            if !chunk.isEmpty {
                guard let format else {
                    fail(
                        DictateAudioProcessorError.conversionFailed(
                            "The live upload tap format was never bound."
                        )
                    )
                    return
                }
                guard convertAndWrite(chunk, sourceFormat: format) else { return }
            }
            if shouldFinalize {
                finalizeStream()
                return
            }
            if chunk.isEmpty {
                return
            }
        }
    }

    private func convertAndWrite(
        _ chunk: Data,
        sourceFormat: AVAudioFormat
    ) -> Bool {
        do {
            let frames = try convertedFrames(from: chunk, sourceFormat: sourceFormat)
            lock.lock()
            convertedSampleCount += frames.count
            let overLimit = convertedSampleCount > Self.maximumStreamedSamples
            lock.unlock()
            if overLimit {
                fail(
                    DictateTranscriptionError.recordingTooLarge(provider)
                )
                return false
            }
            var pcm = Data()
            frames.withUnsafeBufferPointer {
                Self.appendInt16LE($0, to: &pcm)
            }
            return writeData(pcm)
        } catch {
            fail(error)
            return false
        }
    }

    private func convertedFrames(
        from chunk: Data,
        sourceFormat: AVAudioFormat
    ) throws -> [Float] {
        try ensureConverter(sourceFormat: sourceFormat)
        guard let converter,
              let converterInput,
              let converterOutput else {
            throw DictateAudioProcessorError.conversionFailed(
                "The live upload converter was unavailable."
            )
        }
        let frameCount = chunk.count / MemoryLayout<Float>.size
        guard frameCount > 0,
              frameCount <= Self.inputChunkCapacity else {
            throw DictateAudioProcessorError.conversionFailed(
                "The live upload chunk was invalid."
            )
        }
        chunk.withUnsafeBytes { raw in
            let source = raw.baseAddress!.assumingMemoryBound(to: Float.self)
            converterInput.floatChannelData?[0].update(
                from: source,
                count: frameCount
            )
        }
        converterInput.frameLength = AVAudioFrameCount(frameCount)
        var collected: [Float] = []
        var supplied = false
        var calls = 0
        while true {
            calls += 1
            guard calls <= Self.conversionCallLimit else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter did not consume a live upload chunk."
                )
            }
            converterOutput.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(
                to: converterOutput,
                error: &conversionError
            ) { _, inputStatus in
                if !supplied {
                    supplied = true
                    inputStatus.pointee = .haveData
                    return converterInput
                }
                inputStatus.pointee = .noDataNow
                return nil
            }
            if let outputData = converterOutput.floatChannelData?[0],
               converterOutput.frameLength > 0 {
                collected.append(
                    contentsOf: UnsafeBufferPointer(
                        start: UnsafePointer(outputData),
                        count: Int(converterOutput.frameLength)
                    )
                )
            }
            if status == .error || conversionError != nil {
                throw DictateAudioProcessorError.conversionFailed(
                    conversionError?.localizedDescription
                        ?? "AVAudioConverter reported an unknown error."
                )
            }
            switch status {
            case .inputRanDry:
                return collected
            case .haveData:
                continue
            case .endOfStream:
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter ended before the stream was sealed."
                )
            case .error:
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter reported an unknown error."
                )
            @unknown default:
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter returned an unknown status."
                )
            }
        }
    }

    private func ensureConverter(sourceFormat: AVAudioFormat) throws {
        if converter != nil {
            guard converterSourceFormat == sourceFormat else {
                throw DictateAudioProcessorError.conversionFailed(
                    "The live upload tap format changed mid-stream."
                )
            }
            return
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: AVAudioChannelCount(Self.channelCount),
            interleaved: false
        ), let converterInput = AVAudioPCMBuffer(
            pcmFormat: sourceFormat,
            frameCapacity: AVAudioFrameCount(Self.inputChunkCapacity)
        ), let converterOutput = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(Self.inputChunkCapacity)
        ), let converter = AVAudioConverter(
            from: sourceFormat,
            to: targetFormat
        ) else {
            throw DictateAudioProcessorError.conversionFailed(
                "The live upload converter could not be initialized."
            )
        }
        converter.sampleRateConverterQuality = .max
        self.converter = converter
        converterSourceFormat = sourceFormat
        self.converterInput = converterInput
        self.converterOutput = converterOutput
    }

    private func finalizeStream() {
        do {
            try drainConverterTail()
        } catch {
            fail(error)
            return
        }
        guard writeData(Self.multipartSuffix(boundary: boundary)) else { return }
        outputStream.close()
    }

    private func drainConverterTail() throws {
        guard let converter, let converterOutput else { return }
        var signalled = false
        var calls = 0
        var stalled = 0
        while true {
            calls += 1
            guard calls <= Self.conversionCallLimit else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter did not finish draining."
                )
            }
            converterOutput.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(
                to: converterOutput,
                error: &conversionError
            ) { _, inputStatus in
                if !signalled {
                    signalled = true
                    inputStatus.pointee = .endOfStream
                } else {
                    inputStatus.pointee = .noDataNow
                }
                return nil
            }
            if let outputData = converterOutput.floatChannelData?[0],
               converterOutput.frameLength > 0 {
                let frames = UnsafeBufferPointer(
                    start: UnsafePointer(outputData),
                    count: Int(converterOutput.frameLength)
                )
                var pcm = Data()
                Self.appendInt16LE(frames, to: &pcm)
                lock.lock()
                convertedSampleCount += frames.count
                lock.unlock()
                guard writeData(pcm) else { return }
                stalled = 0
            } else {
                stalled += 1
                guard stalled <= 2 else {
                    throw DictateAudioProcessorError.conversionFailed(
                        "AVAudioConverter stopped while draining its tail."
                    )
                }
            }
            if status == .error || conversionError != nil {
                throw DictateAudioProcessorError.conversionFailed(
                    conversionError?.localizedDescription
                        ?? "AVAudioConverter could not drain its tail."
                )
            }
            if status == .endOfStream { return }
        }
    }

    /// Worker queue only. Returns false when the stream is dead.
    @discardableResult
    private func writeData(_ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            lock.lock()
            let dead = terminalError != nil
            lock.unlock()
            if dead { return false }
            if outputStream.hasSpaceAvailable {
                let written = data.withUnsafeBytes { raw -> Int in
                    let base = raw.baseAddress!
                        .assumingMemoryBound(to: UInt8.self)
                        .advanced(by: offset)
                    return outputStream.write(
                        base,
                        maxLength: data.count - offset
                    )
                }
                if written > 0 {
                    offset += written
                    continue
                }
                if outputStream.streamError != nil {
                    fail(
                        DictateTranscriptionError.networkFailure(provider)
                    )
                    return false
                }
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return true
    }

    private func finalizedTranscript(from data: Data) throws -> String {
        DictateTranscriptionClient.logAssemblyAIServerTiming(data)
        do {
            if provider == .assemblyAI {
                return try DictateTranscriptionClient.assemblyAIFinalText(
                    from: data
                )
            } else {
                return try DictateTranscriptionClient.assemblyAISyncTranscript(
                    from: data
                )
            }
        } catch {
            throw mapStreamError(error)
        }
    }

    private func mapStreamError(_ error: any Error) -> any Error {
        if error is CancellationError {
            return CancellationError()
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return CancellationError()
            case .timedOut:
                return DictateTranscriptionError.timedOut(provider)
            case .notConnectedToInternet, .networkConnectionLost,
                 .internationalRoamingOff, .dataNotAllowed:
                return DictateTranscriptionError.networkUnavailable(provider)
            default:
                return DictateTranscriptionError.networkFailure(provider)
            }
        }
        if Task.isCancelled {
            return CancellationError()
        }
        return error
    }
}

private nonisolated final class LiveUploadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maximumResponseBytes = 2_000_000

    private weak var owner: DictateAssemblyAILiveUpload?
    private let provider: DictateProvider
    private let phase: String
    private let lock = NSLock()
    private var response: HTTPURLResponse?
    private var body = Data()

    init(owner: DictateAssemblyAILiveUpload, provider: DictateProvider, phase: String) {
        self.owner = owner
        self.provider = provider
        self.phase = phase
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        self.response = response as? HTTPURLResponse
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        body.append(data)
        let tooLarge = body.count > Self.maximumResponseBytes
        lock.unlock()
        if tooLarge {
            dataTask.cancel()
            owner?.complete(
                with: .failure(
                    DictateTranscriptionError.responseTooLarge(provider)
                )
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        if let error {
            if (error as? URLError)?.code == .cancelled {
                owner?.complete(with: .failure(CancellationError()))
            } else {
                owner?.complete(with: .failure(error))
            }
            return
        }
        lock.lock()
        let http = response
        let data = body
        lock.unlock()
        guard let http else {
            owner?.complete(
                with: .failure(
                    DictateTranscriptionError.invalidResponse(provider)
                )
            )
            return
        }
        guard (200...299).contains(http.statusCode) else {
            owner?.complete(
                with: .failure(
                    DictateTranscriptionClient.httpError(
                        statusCode: http.statusCode,
                        provider: provider
                    )
                )
            )
            return
        }
        owner?.complete(with: .success(data))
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
