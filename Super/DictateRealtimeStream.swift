@preconcurrency import AVFoundation
import Foundation

/// Assembles dictation text from a realtime socket. Final pieces are deltas
/// since the previous final and are appended verbatim (never trimmed or
/// space-joined); the interim is the provider's current guess for the
/// not-yet-final tail and is only used if the drain times out.
nonisolated struct DictateRealtimeTranscript: Equatable, Sendable {
    private(set) var finalText = ""
    private(set) var interimText = ""

    /// Everything heard so far, including the not-yet-final tail.
    var text: String { finalText + interimText }

    mutating func apply(text: String, isFinal: Bool) {
        if isFinal {
            finalText += text
            interimText = ""
        } else {
            interimText = text
        }
    }
}

nonisolated enum DictateRealtimeMessage: Equatable, Sendable {
    case text(String)
    case data(Data)
}

/// What a provider's server message means to the shared stream engine.
nonisolated enum DictateRealtimeEvent: Equatable, Sendable {
    /// The server greeted the socket; opening messages may go (only when
    /// `waitsForOpened`).
    case opened
    /// The session is configured; audio may flow (only when `waitsForReady`).
    case ready
    case text(String, isFinal: Bool)
    /// The finish command is fully answered. Carries the provider's full
    /// transcript when it sends one; otherwise the accumulated text is used.
    case completed(String?)
    case failed(statusCode: Int?, message: String)
    case ignored
}

/// Provider-specific wire format for `DictateRealtimeStream`.
nonisolated protocol DictateRealtimeAdapter: Sendable {
    var provider: DictateProvider { get }
    /// Short name for log lines, e.g. "Cartesia".
    var logName: String { get }
    /// Model or deployment, for logs.
    var modelDescription: String { get }
    var request: URLRequest { get }
    /// Sent first, in order, before any audio.
    var openingMessages: [DictateRealtimeMessage] { get }
    /// Hold the opening messages until the server reports `.opened`.
    var waitsForOpened: Bool { get }
    /// Hold audio until the server reports `.ready`.
    var waitsForReady: Bool { get }
    /// A transcript may only succeed after an explicit completion event.
    /// A timeout or socket close then fails so the full recording is retried.
    var requiresCompletion: Bool { get }
    /// For providers with no done event: whether the final text just parsed
    /// answers the finish command, which then completes the transcript.
    /// Only asked once the finish command has gone out.
    func finalCompletesAfterFinish() -> Bool
    /// Audio is sent once this much PCM16 is buffered (or at the tail)…
    var minimumChunkBytes: Int { get }
    /// …and never more than this per message.
    var maximumChunkBytes: Int { get }
    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage
    /// Audio first, optionally followed by an in-session checkpoint.
    func audioMessages(_ pcm16: Data) -> [DictateRealtimeMessage]
    /// A nonterminal endpoint may run while the shortcut's release grace
    /// is pending. Capture continues until the gesture is resolved.
    var supportsReleaseCheckpoint: Bool { get }
    func releaseCheckpointMessage() -> DictateRealtimeMessage?
    /// Called once after all audio/checkpoints, before preparing key-up commands.
    func willFinish()
    /// Gracefully close after returning the transcript, outside the paste path.
    var cleanupMessage: DictateRealtimeMessage? { get }
    /// Sent after the last audio chunk at key-up.
    var finishMessage: DictateRealtimeMessage { get }
    /// Some providers need a finalization command followed by a session
    /// termination fence. Sent in order, after all audio has been flushed.
    var finishMessages: [DictateRealtimeMessage] { get }
    /// For providers that may not answer the finish command: once this long
    /// passes after it without a word from the server, ask what that means.
    var unansweredFinishDelay: TimeInterval? { get }
    func finishWentUnanswered() -> DictateRealtimeEvent
    /// For providers that report errors only as the socket's close reason:
    /// the HTTP status it amounts to.
    func statusCode(forCloseReason reason: String) -> Int?
    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?)
}

nonisolated extension DictateRealtimeAdapter {
    var waitsForOpened: Bool { false }
    var requiresCompletion: Bool { false }
    func finalCompletesAfterFinish() -> Bool { false }
    var finishMessages: [DictateRealtimeMessage] { [finishMessage] }
    func audioMessages(_ pcm16: Data) -> [DictateRealtimeMessage] { [audioMessage(pcm16)] }
    var supportsReleaseCheckpoint: Bool { false }
    func releaseCheckpointMessage() -> DictateRealtimeMessage? { nil }
    func willFinish() {}
    var cleanupMessage: DictateRealtimeMessage? { nil }
    var unansweredFinishDelay: TimeInterval? { nil }
    func finishWentUnanswered() -> DictateRealtimeEvent { .ignored }
    func statusCode(forCloseReason reason: String) -> Int? { nil }
}

/// One realtime dictation session over a WebSocket, shared by every
/// streaming provider. Audio streams while the key is held, so most of the
/// transcript is final on the Mac at key-up; release flushes the last audio
/// and the finish command, and the moment the provider answers, the whole
/// text is pasted once and the socket is dropped.
nonisolated final class DictateRealtimeStream: @unchecked Sendable {
    static let sampleRate = 16_000
    /// Release-to-text budget. Providers requiring completion retry the
    /// recording past this; others can use the streamed text as is.
    private static let drainTimeout: Duration = .seconds(5)
    private static let inputChunkCapacity = 48_000
    private static let conversionCallLimit = 64

    private let adapter: any DictateRealtimeAdapter
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let worker = DispatchQueue(
        label: "bartoszbak.org.Super.DictateRealtimeStream",
        qos: .userInitiated
    )
    private let lock = NSLock()

    // Lock-guarded.
    private var boundSampleRate: Double?
    private var pendingFloat = Data()
    private var audioEnded = false
    private var opened: Bool
    private var ready: Bool
    private var finishSent = false
    private var transcript = DictateRealtimeTranscript()
    private var outcome: Result<String, any Error>?
    private var waiter: CheckedContinuation<String, any Error>?
    private var sentSampleCount = 0
    private var releasedAt: TimeInterval?
    private var charactersAtRelease = 0
    private var timeline = Timeline()
    private var sessionTransferred = false
    private var releaseGraceStartedAt: TimeInterval?
    private var releaseCheckpointsSent = 0
    private var failureHandler: (@Sendable (any Error) -> Void)?

    /// Called once if the stream fails (dropped socket, timeout, rejected
    /// key), never on cancel. Lets Dictate warm its offline fallback while
    /// the user may still be speaking.
    var onFailure: (@Sendable (any Error) -> Void)? {
        get { lock.withLock { failureHandler } }
        set { lock.withLock { failureHandler = newValue } }
    }

    // Worker queue only.
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioPCMBuffer?
    private var converterOutput: AVAudioPCMBuffer?
    private var outgoing = Data()
    private var openingIndex = 0
    private var finishIndex = 0
    private var sendInFlight = false
    private var tailDrained = false
    private var audioControlMessages: [DictateRealtimeMessage] = []
    private var unansweredFinishCheck: DispatchWorkItem?
    /// A byte boundary in `outgoing`, so later microphone buffers cannot
    /// push the release checkpoint back behind the rest of the recording.
    private var releaseCheckpointBytesRemaining: Int?

    var provider: DictateProvider { adapter.provider }

    var streamedDuration: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Double(sentSampleCount) / Double(Self.sampleRate)
    }

    /// Header-safe API key check shared by the provider factories.
    static func isUsableAPIKey(_ apiKey: String) -> Bool {
        !apiKey.isEmpty
            && apiKey.count <= 8_192
            && apiKey.unicodeScalars.allSatisfy { (33...126).contains($0.value) }
    }

    init(adapter: any DictateRealtimeAdapter) {
        self.adapter = adapter
        opened = !adapter.waitsForOpened
        ready = !adapter.waitsForReady
        session = URLSession(configuration: DictateURLSessionFactory.makeConfiguration())
        task = session.webSocketTask(with: adapter.request)
        // Sends queue behind the handshake, so audio captured while the
        // socket connects is delivered in order once it opens.
        task.resume()
        receiveNext()
        worker.async { [weak self] in self?.pump() }
    }

    deinit {
        if !sessionTransferred {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
        }
    }

    // MARK: - Audio thread

    /// Realtime tap thread: copies (and downmixes) samples, never blocks on I/O.
    func appendTapBuffer(_ buffer: AVAudioPCMBuffer) {
        let format = buffer.format
        guard format.commonFormat == .pcmFormatFloat32,
              format.sampleRate.isFinite, format.sampleRate > 0,
              format.channelCount >= 1, buffer.frameLength > 0,
              let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channelCount = Int(format.channelCount)

        lock.lock()
        if boundSampleRate == nil {
            boundSampleRate = format.sampleRate
        }
        let usable = outcome == nil && !audioEnded && boundSampleRate == format.sampleRate
        if usable {
            if channelCount == 1, !format.isInterleaved {
                pendingFloat.append(
                    UnsafeRawPointer(channels[0]).assumingMemoryBound(to: UInt8.self),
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
        pendingFloat.reserveCapacity(pendingFloat.count + frames * MemoryLayout<Float>.size)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channelCount {
                let sample = interleaved
                    ? channels[0][frame * stride + channel]
                    : channels[channel][frame]
                sum += sample.isFinite ? sample : 0
            }
            var mono = sum * scale
            withUnsafeBytes(of: &mono) { pendingFloat.append(contentsOf: $0) }
        }
    }

    // MARK: - Finishing

    /// Begin transcribing the existing tail during the gesture's grace.
    /// This does not end capture, resolve the stream, or close the socket.
    func beginReleaseGrace() {
        guard adapter.supportsReleaseCheckpoint else { return }
        lock.lock()
        let active = outcome == nil && !audioEnded
        if active { releaseGraceStartedAt = Self.now }
        lock.unlock()
        guard active else { return }
        worker.async { [weak self] in
            guard let self, !self.isFinished else { return }
            self.lock.lock()
            let ended = self.audioEnded
            self.lock.unlock()
            guard !ended else { return }
            // Convert everything already captured, then pin the checkpoint
            // ahead of future buffers. An in-flight send stays ahead too.
            self.drainPending()
            self.releaseCheckpointBytesRemaining = self.outgoing.count
            self.pump()
        }
    }

    /// A quick re-press or roll onto hands-free withdrew the release.
    /// An endpoint already sent remains an ordinary intermediate turn.
    func cancelReleaseGrace() {
        lock.lock()
        releaseGraceStartedAt = nil
        lock.unlock()
        worker.async { [weak self] in self?.releaseCheckpointBytesRemaining = nil }
    }

    /// Call once capture has stopped: flushes the remaining audio and sends
    /// the finish command right away, so the provider works while the WAV
    /// prepares.
    func endAudio() {
        lock.lock()
        guard !audioEnded else {
            lock.unlock()
            return
        }
        audioEnded = true
        releasedAt = Self.now
        charactersAtRelease = transcript.text.count
        timeline.chunksAtRelease = timeline.chunksSent
        lock.unlock()
        worker.async { [weak self] in self?.drainPending() }
    }

    func finish() async throws -> String {
        endAudio()
        do {
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.awaitOutcome()
                }
                group.addTask { [weak self] in
                    try await Task.sleep(for: Self.drainTimeout)
                    guard let self else { throw CancellationError() }
                    // Settles the outcome either way, so this returns at once
                    // with the same result the other child sees.
                    self.drainTimedOut()
                    return try await self.awaitOutcome()
                }
                guard let result = try await group.next() else { throw CancellationError() }
                group.cancelAll()
                return result
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            throw mappedNetworkError(error)
        }
    }

    func cancel() {
        fail(CancellationError())
    }

    private func awaitOutcome() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if let outcome {
                    lock.unlock()
                    continuation.resume(with: outcome)
                    return
                }
                waiter = continuation
                lock.unlock()
            }
        } onCancel: { [weak self] in
            self?.fail(CancellationError())
        }
    }

    private func drainTimedOut() {
        lock.lock()
        let text = transcript.text
        lock.unlock()
        if adapter.requiresCompletion || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fail(DictateTranscriptionError.timedOut(provider))
        } else {
            DictateLog.warning(
                "Dictate \(adapter.logName) drain timed out; using the streamed text; chars=\(text.count)"
            )
            resolve(via: "timeout")
        }
    }

    private func resolve(via reason: String, transcript provided: String? = nil) {
        let cleanup = adapter.cleanupMessage
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        let timing = timeline.summary(releasedAt: releasedAt, resolvedAt: Self.now)
        let accumulated = transcript.text
        // A supplied final transcript is authoritative, including silence.
        // Falling back to an old intermediate here can invent words.
        let text = provided ?? accumulated
        outcome = .success(text)
        sessionTransferred = cleanup != nil
        let waiter = waiter
        self.waiter = nil
        let releaseToText = releasedAt.map { Self.now - $0 }
        let releaseGraceToText = releaseGraceStartedAt.map { Self.now - $0 }
        let releaseCheckpoints = releaseCheckpointsSent
        let charactersAtRelease = charactersAtRelease
        let streamedSeconds = Double(sentSampleCount) / Double(Self.sampleRate)
        lock.unlock()
        waiter?.resume(returning: text)
        if let cleanup {
            DictateRealtimeSessionCleanup(task: task, session: session).start(with: cleanup)
        } else {
            task.cancel(with: .normalClosure, reason: nil)
            session.finishTasksAndInvalidate()
        }
        DictateLog.info(
            "Dictate \(adapter.logName) stream finished; model=\(adapter.modelDescription); streamedSeconds=\(String(format: "%.2f", streamedSeconds)); releaseToTextMilliseconds=\(releaseToText.map { String(Int($0 * 1_000)) } ?? "unknown"); releaseGraceToTextMilliseconds=\(releaseGraceToText.map { String(Int($0 * 1_000)) } ?? "unknown"); releaseCheckpoints=\(releaseCheckpoints); charsAtRelease=\(charactersAtRelease); finalChars=\(text.count); accumulatedChars=\(accumulated.count); resolvedBy=\(reason); \(timing)"
        )
    }

    private func fail(_ error: any Error) {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        outcome = .failure(error)
        let waiter = waiter
        self.waiter = nil
        pendingFloat = Data()
        let failureHandler = error is CancellationError ? nil : failureHandler
        self.failureHandler = nil
        lock.unlock()
        failureHandler?(error)
        waiter?.resume(throwing: error)
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    private var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return outcome != nil
    }

    // MARK: - Receiving

    private func receiveNext() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                self.handle(message)
                if !self.isFinished {
                    self.receiveNext()
                }
            case .failure(let error):
                self.socketEnded(error)
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        let payload: Data
        switch message {
        case .string(let text): payload = Data(text.utf8)
        case .data(let data): payload = data
        @unknown default: return
        }
        let (event, requestID) = adapter.parse(payload)
        lock.lock()
        timeline.record(event, requestID: requestID, at: Self.now)
        let finishing = finishSent
        lock.unlock()
        apply(event)
        if finishing {
            worker.async { [weak self] in self?.awaitFinishAnswer() }
        }
    }

    private func apply(_ event: DictateRealtimeEvent) {
        switch event {
        case .opened:
            lock.lock()
            opened = true
            lock.unlock()
            worker.async { [weak self] in self?.pump() }
        case .ready:
            lock.lock()
            ready = true
            lock.unlock()
            worker.async { [weak self] in self?.pump() }
        case .text(let text, let isFinal):
            lock.lock()
            transcript.apply(text: text, isFinal: isFinal)
            let finished = finishSent
            lock.unlock()
            let completes = isFinal && finished && adapter.finalCompletesAfterFinish()
            if completes { resolve(via: "commit") }
        case .completed(let full):
            lock.lock()
            let finished = finishSent
            lock.unlock()
            if finished { resolve(via: "completed", transcript: full) }
        case .failed(let statusCode, let message):
            DictateLog.warning(
                "Dictate \(adapter.logName) error event; status=\(statusCode.map(String.init) ?? "none"); message=\(message)"
            )
            fail(error(forStatusCode: statusCode))
        case .ignored:
            break
        }
    }

    /// A clean server close after the finish command also means nothing is
    /// pending.
    private func socketEnded(_ error: any Error) {
        lock.lock()
        let drained = finishSent && task.closeCode != .invalid
        lock.unlock()
        if drained && !adapter.requiresCompletion {
            resolve(via: "socket-close")
            return
        }
        let closeReason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        if !closeReason.isEmpty, let status = adapter.statusCode(forCloseReason: closeReason) {
            DictateLog.warning("Dictate \(adapter.logName) socket closed; code=\(task.closeCode.rawValue); status=\(status)")
            fail(self.error(forStatusCode: status))
        } else if let status = (task.response as? HTTPURLResponse)?.statusCode, status != 101 {
            fail(self.error(forStatusCode: status))
        } else if let urlError = error as? URLError {
            fail(mappedNetworkError(urlError))
        } else {
            fail(DictateTranscriptionError.networkFailure(provider))
        }
    }

    // MARK: - Worker queue

    private func drainPending() {
        lock.lock()
        guard outcome == nil else {
            lock.unlock()
            return
        }
        var chunk = Data()
        swap(&chunk, &pendingFloat)
        let sampleRate = boundSampleRate
        let ended = audioEnded
        lock.unlock()

        do {
            if !chunk.isEmpty, let sampleRate {
                try convert(chunk, sampleRate: sampleRate)
            }
            if ended, !tailDrained {
                try drainConverterTail()
                tailDrained = true
            }
        } catch {
            fail(error)
            return
        }
        pump()
    }

    /// One send in flight at a time keeps messages ordered and paced by the
    /// socket: opening messages, then audio (once ready), then the finish
    /// command after the last chunk.
    private func pump() {
        guard !sendInFlight, !isFinished else { return }
        lock.lock()
        let mayOpen = opened
        lock.unlock()
        guard mayOpen else { return }
        let opening = adapter.openingMessages
        if openingIndex < opening.count {
            let message = opening[openingIndex]
            openingIndex += 1
            send(message, samples: 0, isFinish: false)
            return
        }
        lock.lock()
        let mayStream = ready
        let ended = audioEnded
        lock.unlock()
        guard mayStream else { return }
        // If connection/backpressure outlasted the grace, an unsent
        // speculative checkpoint no longer has a head start to offer.
        if ended { releaseCheckpointBytesRemaining = nil }

        if !audioControlMessages.isEmpty {
            send(audioControlMessages.removeFirst(), samples: 0, isFinish: false)
            return
        }
        if releaseCheckpointBytesRemaining == 0 {
            releaseCheckpointBytesRemaining = nil
            if let message = adapter.releaseCheckpointMessage() {
                lock.lock()
                releaseCheckpointsSent += 1
                lock.unlock()
                send(message, samples: 0, isFinish: false)
                return
            }
        }
        let flushing = tailDrained || releaseCheckpointBytesRemaining != nil
        if outgoing.count >= adapter.minimumChunkBytes || (flushing && !outgoing.isEmpty) {
            let count = min(adapter.maximumChunkBytes, outgoing.count, releaseCheckpointBytesRemaining ?? outgoing.count)
            let chunk = Data(outgoing.prefix(count))
            outgoing.removeSubrange(outgoing.startIndex..<(outgoing.startIndex + count))
            if let remaining = releaseCheckpointBytesRemaining {
                releaseCheckpointBytesRemaining = remaining - count
            }
            let messages = adapter.audioMessages(chunk)
            guard let audio = messages.first else {
                fail(DictateTranscriptionError.networkFailure(provider))
                return
            }
            audioControlMessages = Array(messages.dropFirst())
            send(audio, samples: count / 2, isFinish: false)
        } else if tailDrained, outgoing.isEmpty {
            if finishIndex == 0 { adapter.willFinish() }
            let messages = adapter.finishMessages
            guard finishIndex < messages.count else { return }
            lock.lock()
            finishSent = true
            if finishIndex == 0 { timeline.finishQueuedAt = Self.now }
            lock.unlock()
            let message = messages[finishIndex]
            finishIndex += 1
            send(message, samples: 0, isFinish: true)
        }
    }

    /// Restarted by everything the server says after the finish command.
    private func awaitFinishAnswer() {
        unansweredFinishCheck?.cancel()
        guard let delay = adapter.unansweredFinishDelay, !isFinished else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self, !self.isFinished else { return }
            self.apply(self.adapter.finishWentUnanswered())
        }
        unansweredFinishCheck = check
        worker.asyncAfter(deadline: .now() + delay, execute: check)
    }

    private func send(_ message: DictateRealtimeMessage, samples: Int, isFinish: Bool) {
        sendInFlight = true
        let wire: URLSessionWebSocketTask.Message
        switch message {
        case .text(let text): wire = .string(text)
        case .data(let data): wire = .data(data)
        }
        task.send(wire) { [weak self] error in
            guard let self else { return }
            self.worker.async {
                self.sendInFlight = false
                if let error {
                    self.socketEnded(error)
                    return
                }
                self.lock.lock()
                let opened = self.timeline.recordSendAck(
                    isAudio: samples > 0,
                    isFinish: isFinish,
                    at: Self.now
                )
                if samples > 0 {
                    self.sentSampleCount += samples
                }
                self.lock.unlock()
                if let opened {
                    DictateLog.info(
                        "Dictate \(self.adapter.logName) socket open; firstSendAckMilliseconds=\(opened)"
                    )
                }
                if isFinish { self.awaitFinishAnswer() }
                self.pump()
            }
        }
    }

    private func convert(_ chunk: Data, sampleRate: Double) throws {
        try ensureConverter(sampleRate: sampleRate)
        guard let converter, let converterInput, let converterOutput else {
            throw DictateAudioProcessorError.conversionFailed("The streaming converter was unavailable.")
        }
        var offset = 0
        let totalFrames = chunk.count / MemoryLayout<Float>.size
        while offset < totalFrames {
            let frames = min(Self.inputChunkCapacity, totalFrames - offset)
            chunk.withUnsafeBytes { raw in
                let source = raw.baseAddress!.assumingMemoryBound(to: Float.self).advanced(by: offset)
                converterInput.floatChannelData?[0].update(from: source, count: frames)
            }
            converterInput.frameLength = AVAudioFrameCount(frames)
            offset += frames

            var supplied = false
            var calls = 0
            while true {
                calls += 1
                guard calls <= Self.conversionCallLimit else {
                    throw DictateAudioProcessorError.conversionFailed(
                        "AVAudioConverter did not consume a streaming chunk."
                    )
                }
                converterOutput.frameLength = 0
                var conversionError: NSError?
                let status = converter.convert(to: converterOutput, error: &conversionError) { _, inputStatus in
                    if !supplied {
                        supplied = true
                        inputStatus.pointee = .haveData
                        return converterInput
                    }
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                appendConverted(converterOutput)
                if status == .error || conversionError != nil {
                    throw DictateAudioProcessorError.conversionFailed(
                        conversionError?.localizedDescription ?? "AVAudioConverter reported an unknown error."
                    )
                }
                if status != .haveData { break }
            }
        }
    }

    private func drainConverterTail() throws {
        guard let converter, let converterOutput else { return }
        var signalled = false
        for _ in 0..<Self.conversionCallLimit {
            converterOutput.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: converterOutput, error: &conversionError) { _, inputStatus in
                inputStatus.pointee = signalled ? .noDataNow : .endOfStream
                signalled = true
                return nil
            }
            appendConverted(converterOutput)
            if status == .error || conversionError != nil {
                throw DictateAudioProcessorError.conversionFailed(
                    conversionError?.localizedDescription ?? "AVAudioConverter could not drain its tail."
                )
            }
            if status == .endOfStream || converterOutput.frameLength == 0 { return }
        }
    }

    private func appendConverted(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        DictateAssemblyAILiveUpload.appendInt16LE(
            UnsafeBufferPointer(start: UnsafePointer(samples), count: Int(buffer.frameLength)),
            to: &outgoing
        )
    }

    private func ensureConverter(sampleRate: Double) throws {
        guard converter == nil else { return }
        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(Self.sampleRate),
            channels: 1,
            interleaved: false
        ), let input = AVAudioPCMBuffer(
            pcmFormat: sourceFormat,
            frameCapacity: AVAudioFrameCount(Self.inputChunkCapacity)
        ), let output = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(Self.inputChunkCapacity)
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw DictateAudioProcessorError.conversionFailed("The streaming converter could not be initialized.")
        }
        converter.sampleRateConverterQuality = .max
        self.converter = converter
        converterInput = input
        converterOutput = output
    }

    // MARK: - Errors

    private func error(forStatusCode statusCode: Int?) -> DictateTranscriptionError {
        guard let statusCode else { return .invalidResponse(provider) }
        return DictateTranscriptionClient.httpError(statusCode: statusCode, provider: provider)
    }

    private func mappedNetworkError(_ error: URLError) -> any Error {
        switch error.code {
        case .cancelled:
            return CancellationError()
        case .timedOut:
            return DictateTranscriptionError.timedOut(provider)
        case .notConnectedToInternet, .networkConnectionLost, .internationalRoamingOff, .dataNotAllowed:
            return DictateTranscriptionError.networkUnavailable(provider)
        default:
            return DictateTranscriptionError.networkFailure(provider)
        }
    }

    fileprivate static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Per-session timestamps (lock-guarded) for diagnosing slow releases:
    /// handshake, readiness, tail chunks, the finish command, and the answer.
    private struct Timeline {
        let startedAt = DictateRealtimeStream.now
        var firstSendAckAt: TimeInterval?
        var readyAt: TimeInterval?
        var chunksSent = 0
        var chunksAtRelease = 0
        var lastAudioAckAt: TimeInterval?
        var finishQueuedAt: TimeInterval?
        var finishAckAt: TimeInterval?
        var firstEventAfterFinishAt: TimeInterval?
        var lastFinalAt: TimeInterval?
        var finalEvents = 0
        var interimEvents = 0
        var finalEventsAfterFinish = 0
        var requestID: String?

        /// Returns the handshake time in ms the first time a send completes.
        mutating func recordSendAck(isAudio: Bool, isFinish: Bool, at time: TimeInterval) -> Int? {
            if isAudio {
                chunksSent += 1
                lastAudioAckAt = time
            } else if isFinish {
                finishAckAt = time
            }
            guard firstSendAckAt == nil else { return nil }
            firstSendAckAt = time
            return Self.ms(startedAt, time)
        }

        mutating func record(_ event: DictateRealtimeEvent, requestID: String?, at time: TimeInterval) {
            if self.requestID == nil { self.requestID = requestID }
            let afterFinish = finishQueuedAt != nil
            if afterFinish, firstEventAfterFinishAt == nil, event != .ignored {
                firstEventAfterFinishAt = time
            }
            switch event {
            case .ready:
                if readyAt == nil { readyAt = time }
            case .text(_, let isFinal):
                if isFinal {
                    finalEvents += 1
                    lastFinalAt = time
                    if afterFinish { finalEventsAfterFinish += 1 }
                } else {
                    interimEvents += 1
                }
            case .opened, .completed, .failed, .ignored:
                break
            }
        }

        func summary(releasedAt: TimeInterval?, resolvedAt: TimeInterval) -> String {
            [
                "handshakeMilliseconds=\(Self.ms(startedAt, firstSendAckAt))",
                "readyMilliseconds=\(Self.ms(startedAt, readyAt))",
                "chunks=\(chunksSent)",
                "tailChunks=\(chunksSent - chunksAtRelease)",
                "releaseToLastAudioAckMilliseconds=\(Self.ms(releasedAt, lastAudioAckAt))",
                "releaseToFinishQueuedMilliseconds=\(Self.ms(releasedAt, finishQueuedAt))",
                "finishSendAckMilliseconds=\(Self.ms(finishQueuedAt, finishAckAt))",
                "finishToFirstEventMilliseconds=\(Self.ms(finishQueuedAt, firstEventAfterFinishAt))",
                "finishToLastFinalMilliseconds=\(Self.ms(finishQueuedAt, lastFinalAt))",
                "finishToResolvedMilliseconds=\(Self.ms(finishQueuedAt, resolvedAt))",
                "finalEvents=\(finalEvents)",
                "finalEventsAfterFinish=\(finalEventsAfterFinish)",
                "interimEvents=\(interimEvents)",
                "requestID=\(requestID ?? "none")",
            ].joined(separator: "; ")
        }

        static func ms(_ start: TimeInterval?, _ end: TimeInterval?) -> String {
            guard let start, let end else { return "none" }
            return String(Int(((end - start) * 1_000).rounded()))
        }

        static func ms(_ start: TimeInterval, _ end: TimeInterval) -> Int {
            Int(((end - start) * 1_000).rounded())
        }
    }
}

/// Owns a completed stream only while its termination handshake drains.
/// This lifetime is independent of the dictation controller and capped at 3 s.
private nonisolated final class DictateRealtimeSessionCleanup: @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let session: URLSession
    private let lock = NSLock()
    private var retained: DictateRealtimeSessionCleanup?
    private var deadline: DispatchWorkItem?
    private var closed = false

    init(task: URLSessionWebSocketTask, session: URLSession) {
        self.task = task
        self.session = session
    }

    func start(with message: DictateRealtimeMessage) {
        let timeout = DispatchWorkItem { [weak self] in self?.close() }
        lock.lock()
        retained = self
        deadline = timeout
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: timeout)
        let wire: URLSessionWebSocketTask.Message
        switch message {
        case .text(let text): wire = .string(text)
        case .data(let data): wire = .data(data)
        }
        task.send(wire) { [weak self] error in
            if error != nil { self?.close() } else { self?.receive() }
        }
    }

    private func receive() {
        lock.lock()
        let active = !closed
        lock.unlock()
        guard active else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure: close()
            case .success(let message):
                let data: Data
                switch message {
                case .string(let text): data = Data(text.utf8)
                case .data(let value): data = value
                @unknown default: close(); return
                }
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if ["Termination", "Error", "error"].contains(json?["type"] as? String ?? "") {
                    close()
                } else {
                    receive()
                }
            }
        }
    }

    private func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        deadline?.cancel()
        deadline = nil
        retained = nil
        lock.unlock()
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

// MARK: - Cartesia

/// Cartesia Ink on the manual-finalize endpoint Cartesia recommends for
/// push-to-talk: binary 100 ms PCM chunks, `finalize` at key-up, and
/// `flush_done` once the tail is transcribed.
nonisolated struct DictateCartesiaRealtimeAdapter: DictateRealtimeAdapter {
    let modelID: String
    let language: DictateCartesiaLanguage
    let keyterms: [String]
    let apiKey: String

    var provider: DictateProvider { .cartesia }
    var logName: String { "Cartesia" }
    var modelDescription: String { modelID }
    var request: URLRequest {
        DictateCartesia.realtimeRequest(
            modelID: modelID,
            language: language,
            keyterms: keyterms,
            apiKey: apiKey
        )
    }
    var openingMessages: [DictateRealtimeMessage] { [] }
    var waitsForReady: Bool { false }
    /// Cartesia recommends ~100 ms chunks: 1,600 samples of 16 kHz PCM16.
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var maximumChunkBytes: Int { minimumChunkBytes }
    var finishMessage: DictateRealtimeMessage { .text("finalize") }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage { .data(pcm16) }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let event = try? JSONDecoder().decode(Event.self, from: payload) else {
            return (.ignored, nil)
        }
        switch event.type {
        case "transcript":
            return (.text(event.text ?? "", isFinal: event.isFinal ?? false), event.requestID)
        case "flush_done", "done":
            return (.completed(nil), event.requestID)
        case "error":
            let message = [event.errorCode, event.message ?? event.title].compactMap { $0 }.joined(separator: ": ")
            return (.failed(statusCode: event.statusCode, message: message), event.requestID)
        default:
            return (.ignored, event.requestID)
        }
    }

    static func stream(
        apiKey: String,
        modelID: String,
        language: DictateCartesiaLanguage,
        keyterms: [String] = []
    ) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey),
              DictateProviderCatalog.models(for: .cartesia).contains(where: { $0.id == modelID })
        else { return nil }
        return DictateRealtimeStream(adapter: DictateCartesiaRealtimeAdapter(
            modelID: modelID,
            language: language,
            keyterms: keyterms,
            apiKey: apiKey
        ))
    }

    private struct Event: Decodable {
        let type: String
        let text: String?
        let isFinal: Bool?
        let statusCode: Int?
        let errorCode: String?
        let title: String?
        let message: String?
        let requestID: String?

        enum CodingKeys: String, CodingKey {
            case type, text, title, message
            case requestID = "request_id"
            case isFinal = "is_final"
            case statusCode = "status_code"
            case errorCode = "error_code"
        }
    }
}

// MARK: - Microsoft MAI

/// MAI-Transcribe-2-Streaming on Microsoft Foundry's OpenAI Realtime-style
/// transcription socket. The session is configured first (no server turn
/// detection), audio goes as small base64 PCM16 appends, `delta` events
/// carry newly final text, and one `commit` at key-up yields `completed`
/// with the whole transcript as fast as the service can produce it.
nonisolated struct DictateMicrosoftMAIRealtimeAdapter: DictateRealtimeAdapter {
    let target: DictateMicrosoftMAITarget
    let apiKey: String
    var language: DictateMicrosoftMAILanguage = .automatic

    var provider: DictateProvider { .microsoftMAI }
    var logName: String { "Microsoft MAI" }
    var modelDescription: String { target.deployment }
    var request: URLRequest { DictateMicrosoftMAI.realtimeRequest(target: target, apiKey: apiKey) }
    var openingMessages: [DictateRealtimeMessage] {
        [.text(DictateMicrosoftMAI.sessionUpdateJSON(deployment: target.deployment, language: language))]
    }
    var waitsForOpened: Bool { true }
    var requiresCompletion: Bool { true }
    /// Settings can't change after the first append, so audio waits for
    /// `session.updated`; it buffers locally meanwhile and is not lost.
    var waitsForReady: Bool { true }
    /// Microsoft suggests 10–20 ms appends for the lowest latency; a backlog
    /// (e.g. while the session configures) goes out in 100 ms pieces.
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 50 * 2 }
    var maximumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var finishMessage: DictateRealtimeMessage { .text(#"{"type":"input_audio_buffer.commit"}"#) }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage {
        .text(#"{"type":"input_audio_buffer.append","audio":""# + pcm16.base64EncodedString() + #""}"#)
    }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let event = try? JSONDecoder().decode(Event.self, from: payload) else {
            return (.ignored, nil)
        }
        let requestID = event.session?.id
        switch event.type {
        case "session.created":
            return (.opened, requestID)
        case "session.updated":
            return (.ready, requestID)
        case "conversation.item.input_audio_transcription.delta":
            return (.text(event.delta ?? "", isFinal: true), requestID)
        case "conversation.item.input_audio_transcription.intermediate":
            return (.text(event.intermediate ?? "", isFinal: false), requestID)
        case "conversation.item.input_audio_transcription.completed":
            guard let transcript = event.transcript else {
                return (.failed(statusCode: nil, message: "Completion did not contain a transcript."), requestID)
            }
            return (.completed(transcript), requestID)
        case "error", "conversation.item.input_audio_transcription.failed":
            let message = [event.error?.code, event.error?.message].compactMap { $0 }.joined(separator: ": ")
            let lowered = message.lowercased()
            let looksUnauthorized = lowered.contains("auth") || lowered.contains("api key") || lowered.contains("api_key")
            return (.failed(statusCode: looksUnauthorized ? 401 : nil, message: message), requestID)
        default:
            return (.ignored, requestID)
        }
    }

    static func stream(
        apiKey: String,
        target: DictateMicrosoftMAITarget,
        language: DictateMicrosoftMAILanguage = .automatic
    ) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey) else { return nil }
        return DictateRealtimeStream(adapter: DictateMicrosoftMAIRealtimeAdapter(target: target, apiKey: apiKey, language: language))
    }

    private struct Event: Decodable {
        let type: String
        let delta: String?
        let intermediate: String?
        let transcript: String?
        let error: ErrorBody?
        let session: Session?

        struct ErrorBody: Decodable {
            let code: String?
            let message: String?
        }

        struct Session: Decodable {
            let id: String?
        }
    }
}

// MARK: - Mistral

/// Voxtral Mini Transcribe Realtime 3 on Mistral's realtime socket:
/// `session.update` once the server greets the socket, audio as base64
/// PCM16 appends once `session.updated` confirms the settings, and
/// `input_audio.end` at key-up. Deltas are never revised, so each is final
/// on arrival; `transcription.done` carries the whole transcript.
nonisolated struct DictateMistralRealtimeAdapter: DictateRealtimeAdapter {
    let apiKey: String
    let sessionUpdate: String

    var provider: DictateProvider { .mistral }
    var logName: String { "Mistral" }
    var modelDescription: String { DictateMistral.realtimeModelID }
    var request: URLRequest { DictateMistral.realtimeRequest(apiKey: apiKey) }
    var openingMessages: [DictateRealtimeMessage] { [.text(sessionUpdate)] }
    /// Mistral asks clients to wait for `session.created` before sending.
    var waitsForOpened: Bool { true }
    /// Settings can't change after the first append; audio buffers locally
    /// until they are confirmed and is not lost.
    var waitsForReady: Bool { true }
    /// Mistral streams 100 ms chunks; a backlog goes out in the same size.
    var minimumChunkBytes: Int { DictateRealtimeStream.sampleRate / 10 * 2 }
    var maximumChunkBytes: Int { minimumChunkBytes }
    var finishMessage: DictateRealtimeMessage { .text(#"{"type":"input_audio.end"}"#) }

    func audioMessage(_ pcm16: Data) -> DictateRealtimeMessage {
        .text(#"{"type":"input_audio.append","audio":""# + pcm16.base64EncodedString() + #""}"#)
    }

    func parse(_ payload: Data) -> (event: DictateRealtimeEvent, requestID: String?) {
        guard let event = try? JSONDecoder().decode(Event.self, from: payload) else {
            return (.ignored, nil)
        }
        let requestID = event.session?.requestID
        switch event.type {
        case "session.created":
            return (.opened, requestID)
        case "session.updated":
            return (.ready, requestID)
        case "transcription.text.delta":
            return (.text(event.text ?? "", isFinal: true), requestID)
        case "transcription.done":
            return (.completed(event.text), requestID)
        case "error":
            let message = [event.error?.code.map { String($0) }, event.error?.message]
                .compactMap { $0 }
                .joined(separator: ": ")
            let lowered = message.lowercased()
            let looksUnauthorized = lowered.contains("unauthorized") || lowered.contains("api key")
            return (.failed(statusCode: looksUnauthorized ? 401 : nil, message: message), requestID)
        default:
            return (.ignored, requestID)
        }
    }

    static func stream(
        apiKey: String,
        delay: DictateMistralDelay,
        language: DictateMistralLanguage,
        contextBias: [String]
    ) -> DictateRealtimeStream? {
        guard DictateRealtimeStream.isUsableAPIKey(apiKey) else { return nil }
        return DictateRealtimeStream(adapter: DictateMistralRealtimeAdapter(
            apiKey: apiKey,
            sessionUpdate: DictateMistral.sessionUpdateJSON(
                delay: delay,
                language: language,
                contextBias: contextBias
            )
        ))
    }

    private struct Event: Decodable {
        let type: String
        let text: String?
        let error: ErrorBody?
        let session: Session?

        /// Only `type` is required, so an unexpected field shape can't hide
        /// an event (an unread error would otherwise wait for the timeout).
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = try container.decode(String.self, forKey: .type)
            text = try? container.decodeIfPresent(String.self, forKey: .text)
            session = try? container.decodeIfPresent(Session.self, forKey: .session)
            if let body = try? container.decodeIfPresent(ErrorBody.self, forKey: .error) {
                error = body
            } else if let message = try? container.decodeIfPresent(String.self, forKey: .error) {
                error = ErrorBody(code: nil, message: message)
            } else {
                error = nil
            }
        }

        enum CodingKeys: String, CodingKey { case type, text, error, session }

        struct ErrorBody: Decodable {
            /// An integer on the realtime socket.
            let code: Int?
            let message: String?

            init(code: Int?, message: String?) {
                self.code = code
                self.message = message
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                code = try? container.decodeIfPresent(Int.self, forKey: .code)
                message = try? container.decodeIfPresent(String.self, forKey: .message)
            }

            enum CodingKeys: String, CodingKey { case code, message }
        }

        struct Session: Decodable {
            let requestID: String?
            enum CodingKeys: String, CodingKey { case requestID = "request_id" }
        }
    }
}
