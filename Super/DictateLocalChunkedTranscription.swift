@preconcurrency import AVFoundation
@preconcurrency import Foundation

/// One recording's on-device consumer; decoding policy belongs to the backend.
nonisolated protocol DictateLocalAudioSession: AnyObject, Sendable {
    var hasBlocks: Bool { get }
    func append(_ samples: UnsafeBufferPointer<Float>)
    func finish() async throws -> String
    func cancel()
}

/// Transcribes a local-model dictation in blocks while the user speaks, so
/// release only finishes the tail. Fed the 16 kHz samples the incremental
/// audio preparation already produces; once the configured minimum is
/// pending, a block is cut in the middle of the latest pause between
/// phrases (or at the quietest moment by the configured maximum), and
/// transcribed in order by the same local model path as a whole recording.
nonisolated final class DictateLocalChunkedTranscription: DictateLocalAudioSession, @unchecked Sendable {
    typealias BlockTranscriber = @Sendable (Data) async throws -> String
    /// The transcript of every block so far, after each block cut while
    /// recording (not the tail cut at release).
    typealias ProgressHandler = @Sendable (String) -> Void

    static let sampleRate = Int(DictateAudioProcessor.targetSampleRate)
    struct BlockSizing: Sendable {
        let minimumDuration: TimeInterval
        let maximumDuration: TimeInterval
        let earliestCut: TimeInterval

        static let standard = BlockSizing(minimumDuration: 7, maximumDuration: 11, earliestCut: 4)
        // Bark loses accuracy on short pieces and handles 32 s cheaply.
        // Keep every recorded block at least 25 s, even if its only pause
        // was near the start; the release tail can still be shorter.
        static let bark = BlockSizing(minimumDuration: 25, maximumDuration: 32, earliestCut: 25)
    }
    private static let tailMargin: TimeInterval = 0.3
    private static let frameSamples = sampleRate / 50
    /// Cuts are scored over 200 ms windows (10 frames).
    private static let windowFrames = 10
    /// A pause is within this much of the noise floor…
    private static let pauseMarginDB = 10.0
    /// …and at least this far below typical speech.
    private static let speechMarginDB = 15.0
    private static let speechFloorDB = -55.0

    private struct Block: Sendable {
        let index: Int
        let range: Range<Int>
        let wav: Data
        var isTail = false
    }

    private let lock = NSLock()
    // Guarded by lock.
    private var samples: [Float] = []
    private var frameLevelsDB: [Double] = []
    private var frameSumOfSquares = 0.0
    private var frameSampleCount = 0
    private var blockStart = 0
    private var blockCount = 0
    private var isClosed = false

    private let blockContinuation: AsyncStream<Block>.Continuation
    private let worker: Task<[String], Error>
    private let transcribe: BlockTranscriber
    private let progress = Progress()
    private let blockSizing: BlockSizing

    init(
        blockSizing: BlockSizing = .standard,
        transcribe: @escaping BlockTranscriber,
        onProgress: ProgressHandler? = nil
    ) {
        self.blockSizing = blockSizing
        let (stream, continuation) = AsyncStream<Block>.makeStream()
        blockContinuation = continuation
        self.transcribe = transcribe
        samples.reserveCapacity(Self.sampleRate * 60)
        let progress = progress
        worker = Task.detached(priority: .userInitiated) {
            var texts: [String] = []
            do {
                for await block in stream {
                    try Task.checkCancellation()
                    let started = ContinuousClock.now
                    let text = try await transcribe(block.wav)
                    let milliseconds = (ContinuousClock.now - started) / .milliseconds(1)
                    let seconds = Double(block.range.count) / Double(Self.sampleRate)
                    Task { @MainActor in
                        SuperLog.info(
                            "Dictate local block transcribed; block=\(block.index); audioSeconds=\(String(format: "%.2f", seconds)); milliseconds=\(Int(milliseconds)); characters=\(text.count)"
                        )
                    }
                    texts.append(text)
                    progress.completed(text)
                    if !block.isTail { onProgress?(Self.join(texts)) }
                }
            } catch {
                progress.fail(error)
                throw error
            }
            progress.fail(CancellationError())
            return texts
        }
    }

    deinit {
        cancel()
    }

    /// Called on the audio preparation queue with each committed run of
    /// 16 kHz samples, including the final one before `prepare()` returns.
    func append(_ newSamples: UnsafeBufferPointer<Float>) {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        samples.append(contentsOf: newSamples)
        for sample in newSamples {
            let value = Double(sample)
            frameSumOfSquares += value * value
            frameSampleCount += 1
            if frameSampleCount == Self.frameSamples {
                frameLevelsDB.append(Self.decibels(frameSumOfSquares / Double(frameSampleCount)))
                frameSumOfSquares = 0
                frameSampleCount = 0
            }
        }
        let block = nextBlock()
        lock.unlock()
        if let block {
            blockContinuation.yield(block)
        }
    }

    /// Whether any block was cut while recording. Without one, the caller
    /// transcribes the trimmed recording exactly as before.
    var hasBlocks: Bool {
        lock.lock()
        defer { lock.unlock() }
        return blockCount > 0
    }

    /// Queues the tail and waits for every block in order. Call after the
    /// recording's `prepare()` succeeded, so every sample has arrived.
    func finish() async throws -> String {
        if let tailBlock = closeAndTakeTail() {
            blockContinuation.yield(tailBlock)
        }
        blockContinuation.finish()
        let texts = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { [worker] in
            worker.cancel()
        }
        return Self.join(texts)
    }

    func cancel() {
        lock.withLock { isClosed = true }
        blockContinuation.finish()
        worker.cancel()
        progress.fail(CancellationError())
    }

    // MARK: - Release speculation

    /// Where finished-or-queued blocks end, for transcribing the rest of
    /// the recording early while the release grace period runs.
    struct SpeculationPoint: Sendable {
        /// 16 kHz sample where the untranscribed tail begins.
        let sample: Int
        /// Blocks queued before that sample.
        let blocks: Int
    }

    func speculationPoint() -> SpeculationPoint {
        lock.lock()
        defer { lock.unlock() }
        return SpeculationPoint(sample: blockStart, blocks: blockCount)
    }

    /// The transcript of the blocks before `point` plus `tail` (16 kHz
    /// samples from `point.sample` on), without closing the transcription:
    /// recording may still continue if the user presses again.
    func speculativeTranscript(
        at point: SpeculationPoint,
        tail: [Float]
    ) async throws -> String {
        var texts = try await progress.texts(count: point.blocks)
        let range = 0..<tail.count
        if tail.count >= Self.sampleRate / 10, Self.peakIsSpeech(tail) {
            texts.append(try await transcribe(Self.wav(tail[range])))
        }
        return Self.join(texts)
    }

    /// Whether the audio from `sample` on holds speech the early transcript
    /// did not cover: at least 60 ms of frames well above the pause level.
    /// A key-release click is shorter. Call after `prepare()` returned.
    func hasSpeech(from sample: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let firstFrame = max(0, sample) / Self.frameSamples
        guard firstFrame < frameLevelsDB.count else { return false }
        let threshold = max(Self.speechFloorDB, pauseLevelDB() + 6)
        return frameLevelsDB[firstFrame...].filter { $0 >= threshold }.count >= 3
    }

    /// Converts captured samples to 16 kHz mono, as the incremental
    /// preparation does for the recording itself.
    static func resample(_ input: [Float], from inputRate: Double) -> [Float]? {
        guard !input.isEmpty, inputRate > 0 else { return [] }
        if abs(inputRate - Double(sampleRate)) < 0.001 { return input }
        guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target),
              let inputBuffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(input.count)),
              let outputBuffer = AVAudioPCMBuffer(
                  pcmFormat: target,
                  frameCapacity: AVAudioFrameCount(Double(input.count) * Double(sampleRate) / inputRate) + 4_096
              ) else { return nil }
        converter.sampleRateConverterQuality = .max
        inputBuffer.frameLength = AVAudioFrameCount(input.count)
        input.withUnsafeBufferPointer { inputBuffer.floatChannelData![0].update(from: $0.baseAddress!, count: input.count) }
        var delivered = false
        var error: NSError?
        let status = converter.convert(to: outputBuffer, error: &error) { _, inputStatus in
            if delivered {
                inputStatus.pointee = .endOfStream
                return nil
            }
            delivered = true
            inputStatus.pointee = .haveData
            return inputBuffer
        }
        guard status != .error, let output = outputBuffer.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: output, count: Int(outputBuffer.frameLength)))
    }

    private static func peakIsSpeech(_ samples: [Float]) -> Bool {
        let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
        return decibels(Double(peak * peak)) >= speechFloorDB
    }

    /// Block transcripts in order, shared with speculation waiting for the
    /// blocks it builds on.
    private final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [String] = []
        private var failure: Error?
        private var waiters: [(count: Int, continuation: CheckedContinuation<[String], Error>)] = []

        func completed(_ text: String) {
            lock.lock()
            texts.append(text)
            let ready = waiters.filter { $0.count <= texts.count }
            waiters.removeAll { $0.count <= texts.count }
            let snapshot = texts
            lock.unlock()
            for waiter in ready {
                waiter.continuation.resume(returning: Array(snapshot.prefix(waiter.count)))
            }
        }

        /// Ends waiting: blocks that never finish cannot be built on.
        func fail(_ error: Error) {
            lock.lock()
            if failure == nil { failure = error }
            let pending = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in pending {
                waiter.continuation.resume(throwing: error)
            }
        }

        func texts(count: Int) async throws -> [String] {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if texts.count >= count {
                    let ready = Array(texts.prefix(count))
                    lock.unlock()
                    continuation.resume(returning: ready)
                } else if let failure {
                    lock.unlock()
                    continuation.resume(throwing: failure)
                } else {
                    waiters.append((count, continuation))
                    lock.unlock()
                }
            }
        }
    }

    /// Joins block transcripts with single spaces.
    static func join(_ texts: [String]) -> String {
        texts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Cut frame within the pending audio's 20 ms frame levels, or nil
    /// while it should keep growing. Scores 200 ms windows between the
    /// margins: the middle of the latest run of pause windows, or the
    /// quietest window's center once the block reaches its maximum.
    static func cutFrame(
        pendingLevelsDB levels: ArraySlice<Double>,
        pauseLevelDB pauseLevel: Double,
        blockSizing: BlockSizing = .standard
    ) -> Int? {
        let frameRate = 50.0
        let pendingDuration = Double(levels.count) / frameRate
        guard pendingDuration >= blockSizing.minimumDuration else { return nil }
        let first = Int(blockSizing.earliestCut * frameRate)
        let last = levels.count - Int(tailMargin * frameRate) - windowFrames
        guard last > first else { return nil }
        let base = levels.startIndex
        var quietestStart = first
        var quietestLevel = Double.infinity
        var pauseRun: ClosedRange<Int>?
        var start = first
        while start <= last {
            var power = 0.0
            for frame in start..<(start + windowFrames) {
                power += pow(10, levels[base + frame] / 10)
            }
            let level = decibels(power / Double(windowFrames))
            // Ties go to the latest window, keeping forced blocks long.
            if level <= quietestLevel {
                quietestLevel = level
                quietestStart = start
            }
            if level <= pauseLevel {
                if let run = pauseRun, run.upperBound == start - 1 {
                    pauseRun = run.lowerBound...start
                } else {
                    pauseRun = start...start
                }
            }
            start += 1
        }
        if let pauseRun {
            return (pauseRun.lowerBound + pauseRun.upperBound) / 2 + windowFrames / 2
        }
        guard pendingDuration >= blockSizing.maximumDuration else { return nil }
        return quietestStart + windowFrames / 2
    }

    private func closeAndTakeTail() -> Block? {
        lock.lock()
        defer { lock.unlock() }
        isClosed = true
        let tail = blockStart..<samples.count
        guard tail.count >= Self.sampleRate / 10, containsSpeech(tail) else { return nil }
        var block = makeBlock(tail)
        block.isTail = true
        return block
    }

    // MARK: - Locked helpers

    private func nextBlock() -> Block? {
        let firstFrame = blockStart / Self.frameSamples
        let pendingFrames = frameLevelsDB.count - firstFrame
        guard Double(pendingFrames) >= blockSizing.minimumDuration * 50,
              let cut = Self.cutFrame(
                  pendingLevelsDB: frameLevelsDB[firstFrame...],
                  pauseLevelDB: pauseLevelDB(),
                  blockSizing: blockSizing
              ) else { return nil }
        let end = min(samples.count, (firstFrame + cut) * Self.frameSamples)
        let range = blockStart..<end
        blockStart = end
        guard containsSpeech(range) else { return nil }
        return makeBlock(range)
    }

    private func makeBlock(_ range: Range<Int>) -> Block {
        blockCount += 1
        return Block(
            index: blockCount,
            range: range,
            wav: Self.wav(samples[range])
        )
    }

    /// The level below which a 200 ms window is a pause: near the noise
    /// floor (10th percentile of 20 ms frames, ignoring digital silence)
    /// and well below typical speech (75th percentile). Continuous speech
    /// without gaps therefore has no pauses and is cut at its quietest.
    private func pauseLevelDB() -> Double {
        let levels = frameLevelsDB.filter { $0 > -100 }.sorted()
        guard !levels.isEmpty else { return Self.speechFloorDB }
        let noiseFloor = levels[levels.count / 10]
        let speech = levels[levels.count * 3 / 4]
        return min(noiseFloor + Self.pauseMarginDB, speech - Self.speechMarginDB)
    }
    private func containsSpeech(_ range: Range<Int>) -> Bool {
        let frames = (range.lowerBound / Self.frameSamples)..<min(
            frameLevelsDB.count,
            (range.upperBound + Self.frameSamples - 1) / Self.frameSamples
        )
        guard !frames.isEmpty else {
            // The final partial frame has no level yet; judge its samples.
            let peak = samples[range].reduce(Float.zero) { max($0, abs($1)) }
            return Self.decibels(Double(peak * peak)) >= Self.speechFloorDB
        }
        return frameLevelsDB[frames].contains { $0 >= Self.speechFloorDB }
    }

    private static func decibels(_ meanSquare: Double) -> Double {
        10 * log10(max(meanSquare, 1e-16))
    }

    /// 16-bit mono PCM WAV, as the local models read whole recordings.
    static func wav(_ samples: ArraySlice<Float>) -> Data {
        let dataBytes = samples.count * 2
        var data = Data(capacity: 44 + dataBytes)
        func append<Value: FixedWidthInteger>(_ value: Value) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(dataBytes))
        var pcm = [Int16](repeating: 0, count: samples.count)
        for (index, sample) in samples.enumerated() {
            let clamped = max(-1, min(1, sample))
            pcm[index] = Int16((clamped < 0 ? clamped * 32_768 : clamped * 32_767).rounded())
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
