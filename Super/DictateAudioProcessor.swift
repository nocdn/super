@preconcurrency import AVFoundation
import Foundation
import os

nonisolated struct DictateRawAudio: Sendable {
    let samples: [Float]
    let sampleRate: Double
    let duration: TimeInterval

    init(
        samples: [Float],
        sampleRate: Double,
        duration: TimeInterval? = nil
    ) {
        self.samples = samples
        self.sampleRate = sampleRate
        self.duration = duration
            ?? (sampleRate > 0 ? Double(samples.count) / sampleRate : 0)
    }
}

nonisolated final class DictateAudioAccumulator: @unchecked Sendable {
    static let defaultMaximumDuration: TimeInterval = 10 * 60
    static let maximumSupportedCaptureSampleRate: Double = 96_000

    fileprivate static let chunkDuration: TimeInterval = 0.75
    private let targetSpareChunkCount: Int

    private static let chunkCleanupQueue = DispatchQueue(
        label: "bartoszbak.org.Super.DictateAudioAccumulator.cleanup",
        qos: .utility
    )

    let sampleRate: Double
    let maximumDuration: TimeInterval

    struct StorageStatistics: Sendable {
        let preallocatedChunkCount: Int
        let asynchronousRefillChunkCount: Int
        let realtimeAllocationCount: Int
        let spareChunkCount: Int
        let spareChunkCapacity: Int
        let maximumObservedSpareChunkCount: Int
    }

    struct TestingHooks: Sendable {
        let appendDidReserve: (@Sendable () -> Void)?
        let sealWillWaitForActiveAppends: (@Sendable () -> Void)?
        let refillWillAllocate: (@Sendable () -> Void)?
        let refillDidAllocate: (@Sendable () -> Void)?
        let incrementalPreparationWillProcessChunk: (@Sendable () -> Void)?
        let incrementalPreparationDidTerminate: (@Sendable () -> Void)?
        let incrementalPreparationDidPerformWork: (@Sendable (UInt64) -> Void)?

        init(
            appendDidReserve: (@Sendable () -> Void)? = nil,
            sealWillWaitForActiveAppends: (@Sendable () -> Void)? = nil,
            refillWillAllocate: (@Sendable () -> Void)? = nil,
            refillDidAllocate: (@Sendable () -> Void)? = nil,
            incrementalPreparationWillProcessChunk: (@Sendable () -> Void)? = nil,
            incrementalPreparationDidTerminate: (@Sendable () -> Void)? = nil,
            incrementalPreparationDidPerformWork: (@Sendable (UInt64) -> Void)? = nil
        ) {
            self.appendDidReserve = appendDidReserve
            self.sealWillWaitForActiveAppends = sealWillWaitForActiveAppends
            self.refillWillAllocate = refillWillAllocate
            self.refillDidAllocate = refillDidAllocate
            self.incrementalPreparationWillProcessChunk =
                incrementalPreparationWillProcessChunk
            self.incrementalPreparationDidTerminate =
                incrementalPreparationDidTerminate
            self.incrementalPreparationDidPerformWork =
                incrementalPreparationDidPerformWork
        }
    }

    fileprivate final class SampleChunk: @unchecked Sendable {
        private var storage: [Float]
        private(set) var count = 0

        init(capacity: Int) {
            storage = [Float](repeating: 0, count: capacity)
        }

        var availableCapacity: Int {
            storage.count - count
        }

        func write(
            from channelData: UnsafePointer<UnsafeMutablePointer<Float>>,
            channelCount: Int,
            isInterleaved: Bool,
            stride: Int,
            sourceFrameOffset: Int,
            frameCount: Int
        ) {
            storage.withUnsafeMutableBufferPointer { destination in
                guard let destinationBase = destination.baseAddress else { return }
                let output = destinationBase.advanced(by: count)

                if channelCount == 1, stride == 1 {
                    output.update(
                        from: channelData[0].advanced(by: sourceFrameOffset),
                        count: frameCount
                    )
                } else if isInterleaved {
                    let source = channelData[0]
                    let scale = 1 / Float(channelCount)
                    for frame in 0..<frameCount {
                        let offset = (sourceFrameOffset + frame) * stride
                        var sum: Float = 0
                        for channel in 0..<channelCount {
                            sum += source[offset + channel]
                        }
                        output[frame] = sum * scale
                    }
                } else {
                    let scale = 1 / Float(channelCount)
                    for frame in 0..<frameCount {
                        let offset = (sourceFrameOffset + frame) * stride
                        var sum: Float = 0
                        for channel in 0..<channelCount {
                            sum += channelData[channel][offset]
                        }
                        output[frame] = sum * scale
                    }
                }
            }
            count += frameCount
        }

        func copySamples(
            to destination: UnsafeMutablePointer<Float>,
            sourceOffset: Int = 0,
            count: Int
        ) {
            storage.withUnsafeBufferPointer { source in
                guard count > 0, let sourceBase = source.baseAddress else { return }
                destination.initialize(
                    from: sourceBase.advanced(by: sourceOffset),
                    count: count
                )
            }
        }

        func withUnsafeSamples<Result>(
            count requestedCount: Int,
            _ body: (UnsafeBufferPointer<Float>) throws -> Result
        ) rethrows -> Result {
            try storage.withUnsafeBufferPointer { samples in
                let count = min(requestedCount, self.count)
                return try body(
                    UnsafeBufferPointer(rebasing: samples.prefix(count))
                )
            }
        }

        func releaseStorage() {
            storage = []
            count = 0
        }
    }

    /// A sealed capture owns the bounded chunks but does not flatten them.
    /// Capture teardown can therefore seal on MainActor and transfer this
    /// Sendable value to asynchronous preparation or off-main raw consumption.
    final class SealedCapture: @unchecked Sendable {
        enum ConsumptionError: LocalizedError, Sendable {
            case alreadyFinalized

            var errorDescription: String? {
                "The sealed recording has already been finalized."
            }
        }

        let sampleRate: Double
        let sampleCount: Int
        let duration: TimeInterval
        let limitReached: Bool
        let captureIsComplete: Bool

        var isEmpty: Bool { sampleCount == 0 }
        var hasCaptureError: Bool { !captureIsComplete }

        private enum State {
            case ready
            case flattening
            case preparing
            case finished(DictateRawAudio)
            case prepared(DictatePreparedAudio)
            case consumed

            var isFinalizationInProgress: Bool {
                switch self {
                case .flattening, .preparing:
                    return true
                case .ready, .finished, .prepared, .consumed:
                    return false
                }
            }
        }

        private enum PreparationStart {
            case cached(DictatePreparedAudio)
            case incremental(DictateIncrementalAudioPreparation)
            case offline
        }

        private let condition = NSCondition()
        private var chunks: [SampleChunk]
        private var incrementalPreparation: DictateIncrementalAudioPreparation?
        private var state = State.ready
        private var retainsOriginalSamples = false

        fileprivate init(
            chunks: [SampleChunk],
            sampleCount: Int,
            sampleRate: Double,
            limitReached: Bool,
            captureIsComplete: Bool,
            incrementalPreparation: DictateIncrementalAudioPreparation?
        ) {
            self.chunks = chunks
            self.incrementalPreparation = incrementalPreparation
            self.sampleCount = sampleCount
            self.sampleRate = sampleRate
            self.limitReached = limitReached
            self.captureIsComplete = captureIsComplete
            duration = sampleRate.isFinite && sampleRate > 0
                ? Double(sampleCount) / sampleRate
                : 0
        }

        deinit {
            incrementalPreparation?.cancel()
            var capturedChunks: [SampleChunk] = []
            swap(&capturedChunks, &chunks)
            Self.releaseChunkReferencesOffMain(capturedChunks)
        }

        /// Retains the sealed, native-rate mono capture without copying samples
        /// or delaying preparation. Call before `prepare`/`consume`/`finish`.
        /// The archive can write on a utility worker after the text is pasted.
        func retainOriginalAudio() throws -> OriginalAudio {
            condition.lock()
            defer { condition.unlock() }
            guard case .ready = state else { throw ConsumptionError.alreadyFinalized }
            retainsOriginalSamples = true
            return OriginalAudio(chunks: chunks, sampleCount: sampleCount, sampleRate: sampleRate)
        }

        final class OriginalAudio: @unchecked Sendable {
            let sampleCount: Int
            let sampleRate: Double
            private var chunks: [SampleChunk]

            fileprivate init(chunks: [SampleChunk], sampleCount: Int, sampleRate: Double) {
                self.chunks = chunks
                self.sampleCount = sampleCount
                self.sampleRate = sampleRate
            }

            deinit {
                var capturedChunks: [SampleChunk] = []
                swap(&capturedChunks, &chunks)
                SealedCapture.releaseChunkReferencesOffMain(capturedChunks)
            }

            /// Float32 WAV preserves every captured mono sample, including edge
            /// silence, without resampling, clipping, or integer quantization.
            func writeWAV(to url: URL) throws {
                let file = try AVAudioFile(forWriting: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 32,
                    AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                ], commonFormat: .pcmFormatFloat32, interleaved: false)
                let capacity = chunks.map(\.count).max() ?? 0
                guard capacity > 0,
                      let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(capacity)),
                      let destination = buffer.floatChannelData?[0] else {
                    throw DictateAudioProcessorError.invalidAudio
                }
                var written = 0
                for chunk in chunks {
                    let count = min(chunk.count, sampleCount - written)
                    guard count > 0 else { break }
                    chunk.copySamples(to: destination, count: count)
                    buffer.frameLength = AVAudioFrameCount(count)
                    try file.write(from: buffer)
                    written += count
                }
                guard written == sampleCount else { throw DictateAudioProcessorError.invalidAudio }
            }
        }

        /// Transfers the flattened audio exactly once without retaining it in
        /// this capture. Call this off MainActor. A second call, or a call after
        /// `finish()`, throws instead of manufacturing replacement samples.
        func consume() throws -> DictateRawAudio {
            condition.lock()
            while state.isFinalizationInProgress {
                condition.wait()
            }
            guard case .ready = state else {
                condition.unlock()
                throw ConsumptionError.alreadyFinalized
            }

            state = .flattening
            var capturedChunks: [SampleChunk] = []
            swap(&capturedChunks, &chunks)
            condition.unlock()

            let audio = flatten(&capturedChunks)

            condition.lock()
            state = .consumed
            condition.broadcast()
            condition.unlock()
            return audio
        }

        /// Flattens and caches a stable, idempotent snapshot. Call this off
        /// MainActor, and do not mix this compatibility API with `consume()`.
        func finish() -> DictateRawAudio {
            condition.lock()
            while state.isFinalizationInProgress {
                condition.wait()
            }
            if case let .finished(audio) = state {
                condition.unlock()
                return audio
            }
            guard case .ready = state else {
                condition.unlock()
                preconditionFailure("A consumed recording cannot be finished again.")
            }

            state = .flattening
            var capturedChunks: [SampleChunk] = []
            swap(&capturedChunks, &chunks)
            condition.unlock()

            let audio = flatten(&capturedChunks)

            condition.lock()
            state = .finished(audio)
            condition.broadcast()
            condition.unlock()
            return audio
        }

        /// Finishes the opt-in streaming preparation. With incremental
        /// preparation disabled this compatibility path consumes the raw
        /// capture and runs the same processor off the caller's executor.
        func prepare() async throws -> DictatePreparedAudio {
            try Task.checkCancellation()
            let start = try startPreparation()
            switch start {
            case let .cached(cachedAudio):
                return cachedAudio
            case .offline:
                try Task.checkCancellation()
                return try DictateAudioProcessor.prepare(consume())
            case .incremental:
                break
            }

            guard case let .incremental(preparation) = start else {
                throw ConsumptionError.alreadyFinalized
            }

            do {
                let audio = try await preparation.preparedAudio()
                try Task.checkCancellation()
                let capturedChunks = completeIncrementalPreparation(
                    with: .success(audio)
                )
                Self.releaseChunkReferencesOffMain(capturedChunks)
                return audio
            } catch {
                let capturedChunks = completeIncrementalPreparation(
                    with: .failure(error)
                )
                preparation.cancel()
                Self.releaseChunkReferencesOffMain(capturedChunks)
                throw error
            }
        }

        private func startPreparation() throws -> PreparationStart {
            condition.lock()
            defer { condition.unlock() }
            if case let .prepared(audio) = state {
                return .cached(audio)
            }
            guard case .ready = state else {
                throw ConsumptionError.alreadyFinalized
            }
            guard let incrementalPreparation else {
                return .offline
            }
            state = .preparing
            return .incremental(incrementalPreparation)
        }

        private func completeIncrementalPreparation(
            with result: Result<DictatePreparedAudio, Error>
        ) -> [SampleChunk] {
            var capturedChunks: [SampleChunk] = []
            condition.lock()
            swap(&capturedChunks, &chunks)
            switch result {
            case let .success(audio):
                state = .prepared(audio)
            case .failure:
                state = .consumed
            }
            incrementalPreparation = nil
            condition.broadcast()
            condition.unlock()
            return capturedChunks
        }

        private func flatten(
            _ capturedChunks: inout [SampleChunk]
        ) -> DictateRawAudio {
            condition.lock()
            let preparation = incrementalPreparation
            incrementalPreparation = nil
            let retainsOriginalSamples = self.retainsOriginalSamples
            condition.unlock()
            if let preparation {
                preparation.cancel()
                preparation.waitUntilWorkerStops()
            }
            let samples = [Float](unsafeUninitializedCapacity: sampleCount) {
                destination,
                initializedCount in
                guard let destinationBase = destination.baseAddress else {
                    initializedCount = 0
                    return
                }

                var copiedCount = 0
                for chunk in capturedChunks {
                    let count = min(
                        chunk.count,
                        max(0, sampleCount - copiedCount)
                    )
                    chunk.copySamples(
                        to: destinationBase.advanced(by: copiedCount),
                        count: count
                    )
                    copiedCount += count
                    if !retainsOriginalSamples { chunk.releaseStorage() }
                }
                initializedCount = copiedCount
            }
            capturedChunks.removeAll(keepingCapacity: false)
            return DictateRawAudio(
                samples: samples,
                sampleRate: sampleRate,
                duration: duration
            )
        }

        private static func releaseChunkReferencesOffMain(
            _ chunks: [SampleChunk]
        ) {
            guard !chunks.isEmpty else { return }
            DictateAudioAccumulator.chunkCleanupQueue.async {
                withExtendedLifetime(chunks) {}
            }
        }
    }

    private enum State {
        case capturing
        case sealing
        case sealed(SealedCapture)
    }

    // Append may take appendLock and then condition. Seal deliberately releases
    // condition before taking appendLock to preserve this lock order.
    private let condition = NSCondition()
    private let appendLock = NSLock()
    private let maximumSampleCount: Int
    private let chunkSampleCapacity: Int
    private let maximumChunkCount: Int
    private let testingHooks: TestingHooks
    private let spareRefillQueue: DispatchQueue
    private var spareRefillSource: DispatchSourceUserDataAdd?
    private var incrementalPreparation: DictateIncrementalAudioPreparation?
    private var chunks: [SampleChunk] = []
    private var spareChunks: [SampleChunk] = []
    private var sampleCount = 0
    private var writtenSampleCount = 0
    private var activeAppendCount = 0
    private var storedLimitReached = false
    private var storedHasCaptureError = false
    private var storedTerminalSignalEmitted = false
    private var storageAcceptsRefills = false
    private var storageIsSealed = false
    private var preallocatedChunkCount = 0
    private var asynchronousRefillChunkCount = 0
    private var realtimeAllocationCount = 0
    private var maximumObservedSpareChunkCount = 0
    private var state = State.capturing

    init(
        sampleRate: Double,
        maximumDuration: TimeInterval = DictateAudioAccumulator.defaultMaximumDuration,
        preparesIncrementally: Bool = false,
        targetSampleSink: DictateTargetSampleSink? = nil,
        preparationChunkDuration: TimeInterval? = nil,
        testingHooks: TestingHooks = TestingHooks()
    ) {
        self.sampleRate = sampleRate
        self.testingHooks = testingHooks
        spareRefillQueue = DispatchQueue(
            label: "bartoszbak.org.Super.DictateAudioAccumulator.refill",
            qos: .utility
        )
        self.maximumDuration = maximumDuration.isFinite && maximumDuration > 0
            ? min(maximumDuration, Self.defaultMaximumDuration)
            : 0

        let chunkDuration = preparationChunkDuration.flatMap { value in
            value.isFinite && value > 0 ? min(Self.chunkDuration, max(0.1, value)) : nil
        } ?? Self.chunkDuration
        targetSpareChunkCount = Int(ceil(3 * Self.chunkDuration / chunkDuration))
        if Self.supportsCaptureSampleRate(sampleRate), self.maximumDuration > 0 {
            maximumSampleCount = max(
                1,
                Int((sampleRate * self.maximumDuration).rounded(.down))
            )
            chunkSampleCapacity = min(
                maximumSampleCount,
                max(1, Int((sampleRate * chunkDuration).rounded(.up)))
            )
        } else {
            maximumSampleCount = 0
            chunkSampleCapacity = 0
        }
        maximumChunkCount = chunkSampleCapacity > 0
            ? (maximumSampleCount + chunkSampleCapacity - 1) / chunkSampleCapacity
            : 0

        if preparesIncrementally, chunkSampleCapacity > 0 {
            incrementalPreparation = DictateIncrementalAudioPreparation(
                sourceSampleRate: sampleRate,
                inputChunkCapacity: chunkSampleCapacity,
                maximumChunkCount: maximumChunkCount,
                targetSampleSink: targetSampleSink,
                testingHooks: testingHooks
            )
        }

        if chunkSampleCapacity > 0 {
            // Reserve the complete chunk table plus 2.25 seconds of spares.
            // Rollover then only moves references on the realtime callback.
            chunks.reserveCapacity(maximumChunkCount)
            spareChunks.reserveCapacity(targetSpareChunkCount)
            chunks.append(SampleChunk(capacity: chunkSampleCapacity))
            let initialSpareCount = min(
                targetSpareChunkCount,
                maximumChunkCount - 1
            )
            for _ in 0..<initialSpareCount {
                spareChunks.append(SampleChunk(capacity: chunkSampleCapacity))
            }
            preallocatedChunkCount = 1 + initialSpareCount
            maximumObservedSpareChunkCount = initialSpareCount
            storageAcceptsRefills = true

            if maximumChunkCount > preallocatedChunkCount {
                let source = DispatchSource.makeUserDataAddSource(
                    queue: spareRefillQueue
                )
                source.setEventHandler { [weak self] in
                    self?.replenishSpareChunks()
                }
                source.resume()
                spareRefillSource = source
            }
        } else {
            storedHasCaptureError = true
        }
    }

    static func supportsCaptureSampleRate(_ sampleRate: Double) -> Bool {
        sampleRate.isFinite
            && sampleRate > 0
            && sampleRate <= maximumSupportedCaptureSampleRate
    }

    deinit {
        spareRefillSource?.cancel()
        incrementalPreparation?.cancel()
    }

    var limitReached: Bool {
        condition.lock()
        defer { condition.unlock() }
        return storedLimitReached
    }

    var hasCaptureError: Bool {
        condition.lock()
        defer { condition.unlock() }
        return storedHasCaptureError
    }

    var storageStatistics: StorageStatistics {
        appendLock.lock()
        defer { appendLock.unlock() }
        return StorageStatistics(
            preallocatedChunkCount: preallocatedChunkCount,
            asynchronousRefillChunkCount: asynchronousRefillChunkCount,
            realtimeAllocationCount: realtimeAllocationCount,
            spareChunkCount: spareChunks.count,
            spareChunkCapacity: min(
                targetSpareChunkCount,
                max(0, maximumChunkCount - 1)
            ),
            maximumObservedSpareChunkCount: maximumObservedSpareChunkCount
        )
    }

    /// Copies the transient tap buffer immediately without retaining it. The
    /// return value is true only for the first terminal event: either the
    /// duration cap or a capture-storage failure. The sticky properties expose
    /// which event occurred.
    @discardableResult
    func append(from buffer: AVAudioPCMBuffer, onAcceptedBuffer: () -> Void = {}) -> Bool {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              buffer.format.channelCount > 0,
              buffer.frameLength > 0,
              Self.supportsCaptureSampleRate(sampleRate),
              abs(buffer.format.sampleRate - sampleRate) <= max(0.5, sampleRate * 0.000_001),
              let channelData = buffer.floatChannelData else {
            return false
        }

        appendLock.lock()
        defer { appendLock.unlock() }

        condition.lock()
        guard case .capturing = state, !storedHasCaptureError else {
            condition.unlock()
            return false
        }

        let remaining = maximumSampleCount - sampleCount
        guard remaining > 0 else {
            condition.unlock()
            return false
        }

        let bufferFrameCount = Int(buffer.frameLength)
        let desiredFrameCount = min(bufferFrameCount, remaining)
        let frameCount = min(
            desiredFrameCount,
            availableStorageSampleCount()
        )
        let exhaustedSparePool = frameCount < desiredFrameCount
        sampleCount += frameCount
        if frameCount > 0 {
            activeAppendCount += 1
        }
        let didReachLimit = !exhaustedSparePool
            && sampleCount == maximumSampleCount
        if didReachLimit {
            storedLimitReached = true
        }
        if exhaustedSparePool {
            storedHasCaptureError = true
        }
        var didEmitTerminalSignal = false
        if didReachLimit || exhaustedSparePool {
            storageAcceptsRefills = false
            if !storedTerminalSignalEmitted {
                storedTerminalSignalEmitted = true
                didEmitTerminalSignal = true
            }
        }
        condition.unlock()

        guard frameCount > 0 else {
            return didEmitTerminalSignal
        }

        testingHooks.appendDidReserve?()
        defer {
            condition.lock()
            activeAppendCount -= 1
            if activeAppendCount == 0 {
                condition.broadcast()
            }
            condition.unlock()
        }

        // Delivery to streaming providers is part of the accepted callback.
        // seal() waits for it and prevents any later buffer from reaching them.
        onAcceptedBuffer()

        let channelCount = Int(buffer.format.channelCount)
        let stride = buffer.format.isInterleaved
            ? max(channelCount, Int(buffer.stride))
            : max(1, Int(buffer.stride))
        var copiedFrameCount = 0
        var usedSpareChunk = false
        while copiedFrameCount < frameCount {
            let chunk: SampleChunk
            if let currentChunk = chunks.last,
               currentChunk.availableCapacity > 0 {
                chunk = currentChunk
            } else {
                guard let nextChunk = spareChunks.popLast() else { break }
                chunks.append(nextChunk)
                chunk = nextChunk
                usedSpareChunk = true
            }

            let count = min(
                frameCount - copiedFrameCount,
                chunk.availableCapacity
            )
            chunk.write(
                from: channelData,
                channelCount: channelCount,
                isInterleaved: buffer.format.isInterleaved,
                stride: stride,
                sourceFrameOffset: copiedFrameCount,
                frameCount: count
            )
            copiedFrameCount += count
            writtenSampleCount += count
            if chunk.availableCapacity == 0 {
                incrementalPreparation?.publish(
                    chunk: chunk,
                    index: chunks.count - 1,
                    sampleCount: chunk.count
                )
            }
        }

        if copiedFrameCount < frameCount {
            condition.lock()
            sampleCount -= frameCount - copiedFrameCount
            storedLimitReached = false
            storedHasCaptureError = true
            if !storedTerminalSignalEmitted {
                storedTerminalSignalEmitted = true
                didEmitTerminalSignal = true
            }
            condition.unlock()
            storageAcceptsRefills = false
        }
        if usedSpareChunk, storageAcceptsRefills {
            // The source is created during init; merging data avoids allocating
            // and enqueuing a new closure from the audio callback.
            spareRefillSource?.add(data: 1)
        }
        return didEmitTerminalSignal
    }

    /// Called only while `appendLock` is held.
    private func availableStorageSampleCount() -> Int {
        var available = chunks.last?.availableCapacity ?? 0
        for chunk in spareChunks {
            available += chunk.availableCapacity
        }
        return available
    }

    private func replenishSpareChunks() {
        while true {
            appendLock.lock()
            let targetCount = min(
                targetSpareChunkCount,
                max(0, maximumChunkCount - chunks.count)
            )
            let shouldAllocate = !storageIsSealed
                && storageAcceptsRefills
                && spareChunks.count < targetCount
            appendLock.unlock()
            guard shouldAllocate else { return }

            testingHooks.refillWillAllocate?()
            let chunk = SampleChunk(capacity: chunkSampleCapacity)

            appendLock.lock()
            let updatedTargetCount = min(
                targetSpareChunkCount,
                max(0, maximumChunkCount - chunks.count)
            )
            let storedChunk = !storageIsSealed
                && storageAcceptsRefills
                && spareChunks.count < updatedTargetCount
            if storedChunk {
                spareChunks.append(chunk)
                asynchronousRefillChunkCount += 1
                maximumObservedSpareChunkCount = max(
                    maximumObservedSpareChunkCount,
                    spareChunks.count
                )
            }
            appendLock.unlock()

            guard storedChunk else {
                chunk.releaseStorage()
                return
            }
            testingHooks.refillDidAllocate?()
        }
    }

    /// Copies the samples written so far from `start` on while capture
    /// continues; the release grace period transcribes them early. Holds
    /// the append lock only for the copy (well under a millisecond for the
    /// few seconds a tail spans).
    func copyWrittenSamples(from start: Int, limit: Int? = nil) -> [Float] {
        appendLock.lock()
        defer { appendLock.unlock() }
        let start = max(0, start)
        guard !storageIsSealed, chunkSampleCapacity > 0, start < writtenSampleCount else { return [] }
        let remaining = writtenSampleCount - start
        let end = start + min(remaining, max(0, limit ?? remaining))
        return [Float](unsafeUninitializedCapacity: end - start) { destination, initializedCount in
            guard let base = destination.baseAddress else {
                initializedCount = 0
                return
            }
            var copied = 0
            var chunkIndex = start / chunkSampleCapacity
            var offset = start % chunkSampleCapacity
            while copied < end - start, chunkIndex < chunks.count {
                let chunk = chunks[chunkIndex]
                let count = min(chunk.count - offset, end - start - copied)
                guard count > 0 else { break }
                chunk.copySamples(to: base.advanced(by: copied), sourceOffset: offset, count: count)
                copied += count
                chunkIndex += 1
                offset = 0
            }
            initializedCount = copied
        }
    }

    /// Stops future appends and transfers chunk ownership without flattening.
    /// This is intentionally cheap enough for capture teardown on MainActor.
    func seal() -> SealedCapture {
        condition.lock()
        while case .sealing = state {
            condition.wait()
        }
        if case let .sealed(capture) = state {
            condition.unlock()
            return capture
        }

        state = .sealing
        if activeAppendCount > 0 {
            testingHooks.sealWillWaitForActiveAppends?()
        }
        while activeAppendCount > 0 {
            condition.wait()
        }

        // These terminal flags and the reserved count are immutable after the
        // state changes to sealing. Snapshot them only after every accepted
        // append has published completion.
        let reservedSampleCount = sampleCount
        let capturedLimitReached = storedLimitReached
        let capturedHasCaptureError = storedHasCaptureError
        condition.unlock()

        var capturedChunks: [SampleChunk] = []
        var unusedSpareChunks: [SampleChunk] = []
        appendLock.lock()
        storageIsSealed = true
        storageAcceptsRefills = false
        swap(&capturedChunks, &chunks)
        swap(&unusedSpareChunks, &spareChunks)
        let capturedSampleCount = writtenSampleCount
        writtenSampleCount = 0
        let refillSource = spareRefillSource
        spareRefillSource = nil
        appendLock.unlock()

        refillSource?.cancel()
        if !unusedSpareChunks.isEmpty {
            let spareChunksToRelease = unusedSpareChunks
            unusedSpareChunks.removeAll(keepingCapacity: false)
            spareRefillQueue.async {
                for chunk in spareChunksToRelease {
                    chunk.releaseStorage()
                }
            }
        }

        let countsAreConsistent = reservedSampleCount == capturedSampleCount
        let captureHasError = capturedHasCaptureError || !countsAreConsistent
        let preparation = incrementalPreparation
        incrementalPreparation = nil
        preparation?.seal(
            finalChunk: capturedChunks.last,
            finalChunkIndex: max(0, capturedChunks.count - 1),
            finalChunkSampleCount: capturedChunks.last?.count ?? 0,
            chunkCount: capturedSampleCount > 0 ? capturedChunks.count : 0,
            totalInputSampleCount: capturedSampleCount,
            originalDuration: sampleRate.isFinite && sampleRate > 0
                ? Double(capturedSampleCount) / sampleRate
                : 0
        )
        let capture = SealedCapture(
            chunks: capturedChunks,
            sampleCount: capturedSampleCount,
            sampleRate: sampleRate,
            limitReached: capturedLimitReached,
            captureIsComplete: !captureHasError,
            incrementalPreparation: preparation
        )

        condition.lock()
        storedHasCaptureError = captureHasError
        state = .sealed(capture)
        condition.broadcast()
        condition.unlock()
        return capture
    }

    /// Seals and returns a stable, idempotent raw snapshot. Incremental
    /// production capture should instead call `seal()` and await `prepare()`.
    func finish() -> DictateRawAudio {
        seal().finish()
    }
}

/// Owns one queue-confined converter for the lifetime of an opt-in capture.
/// Full native-rate chunks are published only after the tap has finished
/// writing them; the final partial chunk is published by `seal()`.
private nonisolated final class DictateIncrementalAudioPreparation: @unchecked Sendable {
    typealias SampleChunk = DictateAudioAccumulator.SampleChunk

    private enum Work {
        case process(SampleChunk, index: Int, sampleCount: Int)
        case finish(totalInputSampleCount: Int, originalDuration: TimeInterval)
        case fail(String)
        case cancel
        case wait
    }

    private let sourceSampleRate: Double
    private let inputChunkCapacity: Int
    private let targetSampleSink: DictateTargetSampleSink?
    private let testingHooks: DictateAudioAccumulator.TestingHooks
    private let condition = NSCondition()
    private let queue: DispatchQueue
    private let workSource: DispatchSourceUserDataAdd
    private var chunks: [SampleChunk?]
    private var chunkSampleCounts: [Int]
    private var isSealed = false
    private var sealedChunkCount = 0
    private var sealedInputSampleCount = 0
    private var sealedOriginalDuration: TimeInterval = 0
    private var sealMetadataIsValid = true
    private var cancellationRequested = false
    private var workerDidStop = false
    private var terminalResult: Result<DictatePreparedAudio, Error>?
    private var waiters: [CheckedContinuation<DictatePreparedAudio, Error>] = []

    // Accessed only by the serial worker queue.
    private var nextChunkIndex = 0
    private var processor: DictateStreamingAudioProcessor?
    private var sourceWasCancelled = false

    init(
        sourceSampleRate: Double,
        inputChunkCapacity: Int,
        maximumChunkCount: Int,
        targetSampleSink: DictateTargetSampleSink?,
        testingHooks: DictateAudioAccumulator.TestingHooks
    ) {
        self.sourceSampleRate = sourceSampleRate
        self.inputChunkCapacity = inputChunkCapacity
        self.targetSampleSink = targetSampleSink
        self.testingHooks = testingHooks
        chunks = [SampleChunk?](
            repeating: nil,
            count: max(0, maximumChunkCount)
        )
        chunkSampleCounts = [Int](
            repeating: 0,
            count: max(0, maximumChunkCount)
        )

        let queue = DispatchQueue(
            label: "bartoszbak.org.Super.DictateAudioAccumulator.prepare",
            qos: .userInitiated
        )
        self.queue = queue
        let source = DispatchSource.makeUserDataAddSource(queue: queue)
        workSource = source
        source.setEventHandler { [weak self] in
            self?.drainAvailableWork()
        }
        source.resume()
    }

    deinit {
        workSource.cancel()
    }

    /// Called from the tap while its existing append lock is held. The slot
    /// tables are fixed-size allocations made before capture begins.
    func publish(chunk: SampleChunk, index: Int, sampleCount: Int) {
        var shouldSignal = false
        condition.lock()
        if terminalResult == nil,
           !isSealed,
           chunks.indices.contains(index),
           chunks[index] == nil,
           sampleCount > 0,
           sampleCount <= inputChunkCapacity {
            chunks[index] = chunk
            chunkSampleCounts[index] = sampleCount
            shouldSignal = true
        }
        condition.unlock()
        if shouldSignal {
            workSource.add(data: 1)
        }
    }

    func seal(
        finalChunk: SampleChunk?,
        finalChunkIndex: Int,
        finalChunkSampleCount: Int,
        chunkCount: Int,
        totalInputSampleCount: Int,
        originalDuration: TimeInterval
    ) {
        var shouldSignal = false
        condition.lock()
        if !isSealed {
            isSealed = true
            sealedChunkCount = chunkCount
            sealedInputSampleCount = totalInputSampleCount
            sealedOriginalDuration = originalDuration
            sealMetadataIsValid = chunkCount >= 0
                && chunkCount <= chunks.count
                && totalInputSampleCount >= 0

            if let finalChunk,
               finalChunkSampleCount > 0,
               finalChunkSampleCount < inputChunkCapacity {
                if chunks.indices.contains(finalChunkIndex),
                   finalChunkIndex < chunkCount,
                   finalChunkSampleCount <= inputChunkCapacity {
                    if chunks[finalChunkIndex] == nil {
                        chunks[finalChunkIndex] = finalChunk
                        chunkSampleCounts[finalChunkIndex] = finalChunkSampleCount
                    }
                } else {
                    sealMetadataIsValid = false
                }
            }
            shouldSignal = terminalResult == nil
        }
        condition.unlock()
        if shouldSignal {
            workSource.add(data: 1)
        }
    }

    func preparedAudio() async throws -> DictatePreparedAudio {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<DictatePreparedAudio, Error>) in
                    self.register(continuation)
                }
            },
            onCancel: { [weak self] in
                self?.cancel()
            }
        )
    }

    func cancel() {
        var cancelledWaiters: [CheckedContinuation<DictatePreparedAudio, Error>] = []
        var shouldScheduleCleanup = false
        condition.lock()
        if terminalResult == nil {
            cancellationRequested = true
            terminalResult = .failure(CancellationError())
            swap(&cancelledWaiters, &waiters)
            shouldScheduleCleanup = !workerDidStop
        }
        condition.unlock()

        for waiter in cancelledWaiters {
            waiter.resume(throwing: CancellationError())
        }
        if shouldScheduleCleanup {
            // This temporary strong capture guarantees that queued chunk
            // references are released by the worker rather than its caller.
            queue.async { [self] in
                drainAvailableWork()
            }
        }
    }

    /// Raw compatibility finalization is documented as off-main and may wait
    /// briefly for a currently-running chunk to relinquish its storage.
    func waitUntilWorkerStops() {
        condition.lock()
        while !workerDidStop {
            condition.wait()
        }
        condition.unlock()
    }

    private func register(
        _ continuation: CheckedContinuation<DictatePreparedAudio, Error>
    ) {
        let result: Result<DictatePreparedAudio, Error>?
        condition.lock()
        result = terminalResult
        if result == nil {
            waiters.append(continuation)
        }
        condition.unlock()

        if let result {
            resume(continuation, with: result)
        }
    }

    private func drainAvailableWork() {
        while true {
            switch nextWork() {
            case let .process(chunk, index, sampleCount):
                do {
                    testingHooks.incrementalPreparationWillProcessChunk?()
                    try measureWorkerOperation {
                        let processor = try activeProcessor()
                        try chunk.withUnsafeSamples(count: sampleCount) { samples in
                            try processor.process(samples)
                        }
                    }
                    condition.lock()
                    chunks[index] = nil
                    chunkSampleCounts[index] = 0
                    nextChunkIndex += 1
                    condition.unlock()
                } catch {
                    stopWorker(with: .failure(error))
                    return
                }

            case let .finish(totalInputSampleCount, originalDuration):
                do {
                    let prepared = try measureWorkerOperation {
                        try activeProcessor().finish(
                            totalInputSampleCount: totalInputSampleCount,
                            originalDuration: originalDuration
                        )
                    }
                    stopWorker(with: .success(prepared))
                } catch {
                    stopWorker(with: .failure(error))
                }
                return

            case let .fail(reason):
                stopWorker(with: .failure(
                    DictateAudioProcessorError.conversionFailed(reason)
                ))
                return

            case .cancel:
                stopWorker(with: nil)
                return

            case .wait:
                return
            }
        }
    }

    private func measureWorkerOperation<Result>(
        _ operation: () throws -> Result
    ) rethrows -> Result {
        guard let didPerformWork = testingHooks.incrementalPreparationDidPerformWork else {
            return try operation()
        }
        let startedAt = DispatchTime.now().uptimeNanoseconds
        defer {
            didPerformWork(DispatchTime.now().uptimeNanoseconds - startedAt)
        }
        return try operation()
    }

    private func nextWork() -> Work {
        condition.lock()
        defer { condition.unlock() }

        guard !workerDidStop else { return .wait }
        if cancellationRequested {
            return .cancel
        }
        if chunks.indices.contains(nextChunkIndex),
           let chunk = chunks[nextChunkIndex] {
            return .process(
                chunk,
                index: nextChunkIndex,
                sampleCount: chunkSampleCounts[nextChunkIndex]
            )
        }
        guard isSealed else { return .wait }
        guard sealMetadataIsValid else {
            return .fail("The sealed incremental capture was inconsistent.")
        }
        if nextChunkIndex < sealedChunkCount {
            return .fail("A published capture chunk was missing.")
        }
        return .finish(
            totalInputSampleCount: sealedInputSampleCount,
            originalDuration: sealedOriginalDuration
        )
    }

    private func activeProcessor() throws -> DictateStreamingAudioProcessor {
        if let processor {
            return processor
        }
        let processor = try DictateStreamingAudioProcessor(
            sourceSampleRate: sourceSampleRate,
            inputChunkCapacity: inputChunkCapacity,
            sampleSink: targetSampleSink,
            cancellationCheck: { [weak self] in
                guard let self, !self.isCancellationRequested else {
                    throw CancellationError()
                }
            }
        )
        self.processor = processor
        return processor
    }

    private var isCancellationRequested: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancellationRequested
    }

    /// Runs only on the worker queue, after no conversion code can still be
    /// reading a chunk.
    private func stopWorker(
        with proposedResult: Result<DictatePreparedAudio, Error>?
    ) {
        processor = nil
        var continuations: [CheckedContinuation<DictatePreparedAudio, Error>] = []
        var retainedChunks: [SampleChunk?] = []
        let result: Result<DictatePreparedAudio, Error>

        condition.lock()
        if terminalResult == nil, let proposedResult {
            terminalResult = proposedResult
        }
        result = terminalResult
            ?? .failure(DictateAudioProcessorError.conversionFailed(
                "Incremental preparation stopped without a result."
            ))
        terminalResult = result
        swap(&continuations, &waiters)
        swap(&retainedChunks, &chunks)
        chunkSampleCounts.removeAll(keepingCapacity: false)
        workerDidStop = true
        condition.broadcast()
        condition.unlock()

        if !sourceWasCancelled {
            sourceWasCancelled = true
            workSource.cancel()
        }
        for continuation in continuations {
            resume(continuation, with: result)
        }
        testingHooks.incrementalPreparationDidTerminate?()
        withExtendedLifetime(retainedChunks) {}
    }

    private func resume(
        _ continuation: CheckedContinuation<DictatePreparedAudio, Error>,
        with result: Result<DictatePreparedAudio, Error>
    ) {
        switch result {
        case let .success(audio):
            continuation.resume(returning: audio)
        case let .failure(error):
            continuation.resume(throwing: error)
        }
    }
}

/// Receives the final 16 kHz samples in order as the incremental
/// preparation commits them, on its worker queue, ending with the last run
/// before `prepare()` returns. The buffer is only valid during the call.
typealias DictateTargetSampleSink = @Sendable (UnsafeBufferPointer<Float>) -> Void

nonisolated struct DictatePreparedAudio: Sendable {
    let data: Data
    let format: String
    let mimeType: String
    let processedDuration: TimeInterval
    let originalDuration: TimeInterval
    let bytes: Int
    /// 20 ms frame levels in dBFS across the full 16 kHz capture before edge
    /// trimming, used to detect trailing speech after a release-time snapshot.
    let frameLevelsDB: [Double]

    init(
        data: Data,
        processedDuration: TimeInterval,
        originalDuration: TimeInterval,
        frameLevelsDB: [Double] = []
    ) {
        self.data = data
        format = "wav"
        mimeType = "audio/wav"
        self.processedDuration = processedDuration
        self.originalDuration = originalDuration
        bytes = data.count
        self.frameLevelsDB = frameLevelsDB
    }

    /// Whether the capture from `sample` (at 16 kHz) onward contains speech:
    /// at least 60 ms of 20 ms frames well above the pause level. A key-release
    /// click is shorter.
    func hasSpeech(from sample: Int) -> Bool {
        let frameSamples = Int(
            DictateAudioProcessor.targetSampleRate * DictateAudioProcessor.vadFrameDuration
        )
        guard frameSamples > 0 else { return false }
        let firstFrame = max(0, sample) / frameSamples
        guard firstFrame < frameLevelsDB.count else { return false }
        let levels = frameLevelsDB.filter { $0 > -100 }.sorted()
        let pauseDB: Double
        if levels.isEmpty {
            pauseDB = DictateAudioProcessor.staticSpeechFloorDB
        } else {
            let noiseFloor = levels[levels.count / 10]
            let speech = levels[levels.count * 3 / 4]
            pauseDB = min(noiseFloor + 10.0, speech - 15.0)
        }
        let threshold = max(DictateAudioProcessor.staticSpeechFloorDB, pauseDB + 6.0)
        return frameLevelsDB[firstFrame...].filter { $0 >= threshold }.count >= 3
    }
}

nonisolated enum DictateAudioProcessorError: LocalizedError, Sendable {
    case invalidAudio
    case recordingTooShort
    case recordingTooLong
    case noMeaningfulSpeech
    case conversionFailed(String)
    case encodingFailed(String)
    case payloadTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidAudio:
            return "The recording contains invalid audio data."
        case .recordingTooShort:
            return "The recording is too short to dictate."
        case .recordingTooLong:
            return "Dictate recordings are limited to ten minutes."
        case .noMeaningfulSpeech:
            return "No speech was detected in the recording."
        case .conversionFailed:
            return "The recording could not be prepared for dictation."
        case .encodingFailed:
            return "The recording could not be encoded for dictation."
        case .payloadTooLarge:
            return "The prepared recording is too large to send."
        }
    }

    var failureReason: String? {
        switch self {
        case let .conversionFailed(reason), let .encodingFailed(reason):
            return reason
        default:
            return nil
        }
    }
}

nonisolated enum DictateAudioProcessor {
    static let targetSampleRate: Double = 16_000
    static let maximumDuration = DictateAudioAccumulator.defaultMaximumDuration
    static let maximumSupportedCaptureSampleRate =
        DictateAudioAccumulator.maximumSupportedCaptureSampleRate
    // Ten minutes of 16 kHz mono PCM16 is 19.2 MB before the WAV header.
    static let maximumPayloadBytes = 32 * 1_024 * 1_024

    fileprivate static let maximumInputBytes = 512 * 1_024 * 1_024
    fileprivate static let minimumInputDuration: TimeInterval = 0.12
    fileprivate static let vadFrameDuration: TimeInterval = 0.020
    fileprivate static let vadPaddingDuration: TimeInterval = 0.150
    fileprivate static let staticSpeechFloorDB = -55.0
    fileprivate static let maximumAdaptiveThresholdDB = -35.0
    fileprivate static let noiseMarginDB = 10.0
    fileprivate static let peakRelativeMarginDB = 8.0
    fileprivate static let hysteresisDB = 5.0
    fileprivate static let minimumSpeechFrames = 5

    static func prepare(_ raw: DictateRawAudio) throws -> DictatePreparedAudio {
        try checkCancellation()
        try validate(raw)

        let inputChunkCapacity = min(
            raw.samples.count,
            max(
                1,
                Int((raw.sampleRate * DictateAudioAccumulator.chunkDuration).rounded(.up))
            )
        )
        let processor = try DictateStreamingAudioProcessor(
            sourceSampleRate: raw.sampleRate,
            inputChunkCapacity: inputChunkCapacity,
            cancellationCheck: checkCancellation
        )
        try raw.samples.withUnsafeBufferPointer { samples in
            guard let baseAddress = samples.baseAddress else { return }
            var offset = 0
            while offset < samples.count {
                try checkCancellation()
                let count = min(inputChunkCapacity, samples.count - offset)
                try processor.process(UnsafeBufferPointer(
                    start: baseAddress.advanced(by: offset),
                    count: count
                ))
                offset += count
            }
        }
        return try processor.finish(
            totalInputSampleCount: raw.samples.count,
            originalDuration: raw.duration
        )
    }

    fileprivate static func validate(_ raw: DictateRawAudio) throws {
        try validate(
            sampleCount: raw.samples.count,
            sampleRate: raw.sampleRate,
            duration: raw.duration
        )
    }

    fileprivate static func validate(
        sampleCount: Int,
        sampleRate: Double,
        duration: TimeInterval
    ) throws {
        guard sampleCount >= 0,
              sampleRate.isFinite,
              sampleRate > 0,
              sampleRate <= maximumSupportedCaptureSampleRate,
              duration.isFinite,
              duration >= 0 else {
            throw DictateAudioProcessorError.invalidAudio
        }
        guard duration <= maximumDuration else {
            throw DictateAudioProcessorError.recordingTooLong
        }
        guard sampleCount > 0 else {
            throw DictateAudioProcessorError.recordingTooShort
        }
        guard sampleCount <= maximumInputBytes / MemoryLayout<Float>.stride else {
            throw DictateAudioProcessorError.recordingTooLong
        }

        let measuredDuration = Double(sampleCount) / sampleRate
        guard measuredDuration <= maximumDuration + (1 / sampleRate) else {
            throw DictateAudioProcessorError.recordingTooLong
        }
        guard measuredDuration >= minimumInputDuration else {
            throw DictateAudioProcessorError.recordingTooShort
        }
        guard abs(measuredDuration - duration) <= max(0.010, 2 / sampleRate) else {
            throw DictateAudioProcessorError.invalidAudio
        }
    }

    fileprivate static func speechRange(
        frameLevelsDB: [Double],
        sampleCount: Int,
        cancellationCheck: () throws -> Void
    ) throws -> Range<Int> {
        let frameSize = Int(targetSampleRate * vadFrameDuration)
        guard frameLevelsDB.count >= minimumSpeechFrames else {
            throw DictateAudioProcessorError.recordingTooShort
        }

        let edgeFrameCount = min(
            frameLevelsDB.count,
            max(
                minimumSpeechFrames,
                Int(ceil(vadPaddingDuration / vadFrameDuration))
            )
        )
        var edgeLevelsDB: [Double] = []
        edgeLevelsDB.reserveCapacity(min(frameLevelsDB.count, edgeFrameCount * 2))
        edgeLevelsDB.append(contentsOf: frameLevelsDB.prefix(edgeFrameCount))
        let trailingEdgeStart = max(edgeFrameCount, frameLevelsDB.count - edgeFrameCount)
        if trailingEdgeStart < frameLevelsDB.count {
            edgeLevelsDB.append(contentsOf: frameLevelsDB[trailingEdgeStart...])
        }

        let peakLevelDB = frameLevelsDB.max() ?? -.infinity
        guard peakLevelDB >= staticSpeechFloorDB else {
            throw DictateAudioProcessorError.noMeaningfulSpeech
        }

        let sortedEdgeLevels = edgeLevelsDB.sorted()
        let noiseIndex = min(
            sortedEdgeLevels.count - 1,
            Int(Double(sortedEdgeLevels.count - 1) * 0.20)
        )
        let edgeNoiseFloorDB = sortedEdgeLevels[noiseIndex]
        let noiseBasedThresholdDB = max(
            staticSpeechFloorDB,
            min(maximumAdaptiveThresholdDB, edgeNoiseFloorDB + noiseMarginDB)
        )
        // If speech occupies both edges, the edge estimate describes speech
        // rather than noise. A narrow peak-relative fallback lets sustained
        // quiet speech through without making short transients long enough to
        // satisfy the minimum run.
        let peakRelativeThresholdDB = max(
            staticSpeechFloorDB,
            peakLevelDB - peakRelativeMarginDB
        )
        let speechThresholdDB = min(
            noiseBasedThresholdDB,
            peakRelativeThresholdDB
        )
        let continuationThresholdDB = speechThresholdDB - hysteresisDB

        var firstSpeechFrame: Int?
        var lastSpeechFrame: Int?
        var runStart: Int?
        var strongFramesInRun = 0
        var belowThresholdFrames = 0
        var lastActiveFrame: Int?

        for (frame, levelDB) in frameLevelsDB.enumerated() {
            if frame.isMultiple(of: 256) {
                try cancellationCheck()
            }
            if levelDB >= speechThresholdDB {
                if runStart == nil {
                    runStart = frame
                    strongFramesInRun = 0
                }
                strongFramesInRun += 1
                belowThresholdFrames = 0
                lastActiveFrame = frame
            } else if runStart != nil, levelDB >= continuationThresholdDB {
                belowThresholdFrames = 0
                lastActiveFrame = frame
            } else if runStart != nil {
                belowThresholdFrames += 1
                if belowThresholdFrames > 2 {
                    runStart = nil
                    strongFramesInRun = 0
                    belowThresholdFrames = 0
                    lastActiveFrame = nil
                }
            }

            if strongFramesInRun >= minimumSpeechFrames,
               let currentRunStart = runStart,
               let activeFrame = lastActiveFrame {
                if firstSpeechFrame == nil {
                    firstSpeechFrame = currentRunStart
                }
                lastSpeechFrame = activeFrame
            }
        }

        guard let firstSpeechFrame, let lastSpeechFrame else {
            throw DictateAudioProcessorError.noMeaningfulSpeech
        }

        let padding = Int(targetSampleRate * vadPaddingDuration)
        let start = max(0, firstSpeechFrame * frameSize - padding)
        let end = min(sampleCount, (lastSpeechFrame + 1) * frameSize + padding)
        guard end > start else {
            throw DictateAudioProcessorError.noMeaningfulSpeech
        }
        return start..<end
    }

    fileprivate static func encodeWAV(
        pcmData: Data,
        sampleRange: Range<Int>,
        cancellationCheck: () throws -> Void
    ) throws -> Data {
        try cancellationCheck()
        guard sampleRange.lowerBound >= 0,
              sampleRange.upperBound >= sampleRange.lowerBound,
              sampleRange.upperBound <= pcmData.count / 2 else {
            throw DictateAudioProcessorError.encodingFailed(
                "The WAV sample range was invalid."
            )
        }

        let dataByteCount = sampleRange.count * 2
        let totalByteCount = 44 + dataByteCount
        guard totalByteCount <= maximumPayloadBytes else {
            throw DictateAudioProcessorError.payloadTooLarge
        }
        guard dataByteCount <= Int(UInt32.max) - 36 else {
            throw DictateAudioProcessorError.payloadTooLarge
        }

        var wav = Data()
        wav.reserveCapacity(totalByteCount)
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // RIFF
        appendLittleEndian(UInt32(36 + dataByteCount), to: &wav)
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // WAVE
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // fmt\u{20}
        appendLittleEndian(UInt32(16), to: &wav)
        appendLittleEndian(UInt16(1), to: &wav) // Linear PCM
        appendLittleEndian(UInt16(1), to: &wav) // Mono
        appendLittleEndian(UInt32(targetSampleRate), to: &wav)
        appendLittleEndian(UInt32(targetSampleRate * 2), to: &wav)
        appendLittleEndian(UInt16(2), to: &wav)
        appendLittleEndian(UInt16(16), to: &wav)
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // data
        appendLittleEndian(UInt32(dataByteCount), to: &wav)

        let byteOffset = sampleRange.lowerBound * 2
        if dataByteCount > 0 {
            pcmData.withUnsafeBytes { rawBytes in
                guard let baseAddress = rawBytes.baseAddress else { return }
                wav.append(
                    baseAddress.assumingMemoryBound(to: UInt8.self)
                        .advanced(by: byteOffset),
                    count: dataByteCount
                )
            }
        }
        try cancellationCheck()
        guard wav.count == totalByteCount else {
            throw DictateAudioProcessorError.encodingFailed(
                "The WAV payload length was inconsistent."
            )
        }
        return wav
    }

    private static func appendLittleEndian<Value: FixedWidthInteger>(
        _ value: Value,
        to data: inout Data
    ) {
        var value = value.littleEndian
        withUnsafeBytes(of: &value) { bytes in
            data.append(contentsOf: bytes)
        }
    }

    fileprivate static func checkCancellation() throws {
        if Task<Never, Never>.isCancelled {
            throw CancellationError()
        }
    }
}

/// Queue-confined streaming converter/collector shared by offline preparation
/// and live incremental preparation. A converter receives `.noDataNow`
/// between capture chunks and one `.endOfStream` when the sealed capture is
/// drained, preserving sample-rate-converter history across every boundary.
private nonisolated final class DictateStreamingAudioProcessor {
    private let sourceSampleRate: Double
    private let inputChunkCapacity: Int
    private let cancellationCheck: () throws -> Void
    private let inputBuffer: AVAudioPCMBuffer
    private let converter: AVAudioConverter?
    private let outputBuffer: AVAudioPCMBuffer?
    private let collector: DictateTargetPCMCollector
    private var didFinish = false

    init(
        sourceSampleRate: Double,
        inputChunkCapacity: Int,
        sampleSink: DictateTargetSampleSink? = nil,
        cancellationCheck: @escaping () throws -> Void
    ) throws {
        guard DictateAudioAccumulator.supportsCaptureSampleRate(sourceSampleRate),
              inputChunkCapacity > 0,
              inputChunkCapacity <= Int(AVAudioFrameCount.max),
              let sourceFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sourceSampleRate,
                  channels: 1,
                  interleaved: false
              ), let inputBuffer = AVAudioPCMBuffer(
                  pcmFormat: sourceFormat,
                  frameCapacity: AVAudioFrameCount(inputChunkCapacity)
              ) else {
            throw DictateAudioProcessorError.conversionFailed(
                "The streaming input buffer could not be initialized."
            )
        }

        self.sourceSampleRate = sourceSampleRate
        self.inputChunkCapacity = inputChunkCapacity
        self.cancellationCheck = cancellationCheck
        self.inputBuffer = inputBuffer
        collector = DictateTargetPCMCollector(
            sampleSink: sampleSink,
            cancellationCheck: cancellationCheck
        )

        if abs(sourceSampleRate - DictateAudioProcessor.targetSampleRate) <= 0.001 {
            converter = nil
            outputBuffer = nil
        } else {
            let ratio = DictateAudioProcessor.targetSampleRate / sourceSampleRate
            let maximumOutputCapacity = Int(
                DictateAudioProcessor.maximumDuration
                    * DictateAudioProcessor.targetSampleRate
            ) + 4_096
            let estimatedOutputSampleCount = ceil(
                Double(inputChunkCapacity) * ratio
            )
            guard estimatedOutputSampleCount.isFinite,
                  estimatedOutputSampleCount > 0,
                  estimatedOutputSampleCount
                    <= Double(maximumOutputCapacity - 4_096) else {
                throw DictateAudioProcessorError.conversionFailed(
                    "The streaming conversion buffer would be too large."
                )
            }
            let outputCapacity = Int(estimatedOutputSampleCount) + 4_096
            guard outputCapacity > 0,
                  outputCapacity <= min(
                      Int(AVAudioFrameCount.max),
                      maximumOutputCapacity
                  ),
                  let targetFormat = AVAudioFormat(
                      commonFormat: .pcmFormatFloat32,
                      sampleRate: DictateAudioProcessor.targetSampleRate,
                      channels: 1,
                      interleaved: false
                  ), let converter = AVAudioConverter(
                      from: sourceFormat,
                      to: targetFormat
                  ), let outputBuffer = AVAudioPCMBuffer(
                      pcmFormat: targetFormat,
                      frameCapacity: AVAudioFrameCount(outputCapacity)
                  ) else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter could not be initialized."
                )
            }
            converter.sampleRateConverterQuality = .max
            self.converter = converter
            self.outputBuffer = outputBuffer
        }
    }

    func process(_ samples: UnsafeBufferPointer<Float>) throws {
        try cancellationCheck()
        guard !didFinish,
              !samples.isEmpty,
              samples.count <= inputChunkCapacity,
              let source = samples.baseAddress,
              let input = inputBuffer.floatChannelData?[0] else {
            throw DictateAudioProcessorError.conversionFailed(
                "The streaming input chunk was invalid."
            )
        }

        for index in samples.indices {
            if index.isMultiple(of: 65_536) {
                try cancellationCheck()
            }
            guard samples[index].isFinite else {
                throw DictateAudioProcessorError.invalidAudio
            }
        }

        input.update(from: source, count: samples.count)
        inputBuffer.frameLength = AVAudioFrameCount(samples.count)
        if converter == nil {
            try collector.append(UnsafeBufferPointer(
                start: input,
                count: samples.count
            ))
        } else {
            try convertLoadedInput()
        }
    }

    func finish(
        totalInputSampleCount: Int,
        originalDuration: TimeInterval
    ) throws -> DictatePreparedAudio {
        try cancellationCheck()
        guard !didFinish else {
            throw DictateAudioProcessorError.conversionFailed(
                "The streaming converter was finalized more than once."
            )
        }
        didFinish = true

        try DictateAudioProcessor.validate(
            sampleCount: totalInputSampleCount,
            sampleRate: sourceSampleRate,
            duration: originalDuration
        )
        if converter != nil {
            try drainEndOfStream()
        }

        let ratio = DictateAudioProcessor.targetSampleRate / sourceSampleRate
        let expectedSampleCount = Int(
            (Double(totalInputSampleCount) * ratio).rounded()
        )
        guard expectedSampleCount > 0,
              expectedSampleCount <= Int(
                  DictateAudioProcessor.maximumDuration
                      * DictateAudioProcessor.targetSampleRate
              ) else {
            throw DictateAudioProcessorError.recordingTooLong
        }

        let targetAudio = try collector.finish(
            expectedSampleCount: expectedSampleCount
        )
        let speechRange = try DictateAudioProcessor.speechRange(
            frameLevelsDB: targetAudio.frameLevelsDB,
            sampleCount: expectedSampleCount,
            cancellationCheck: cancellationCheck
        )
        let processedDuration = Double(speechRange.count)
            / DictateAudioProcessor.targetSampleRate
        guard processedDuration >= DictateAudioProcessor.minimumInputDuration else {
            throw DictateAudioProcessorError.recordingTooShort
        }

        let wav = try DictateAudioProcessor.encodeWAV(
            pcmData: targetAudio.pcmData,
            sampleRange: speechRange,
            cancellationCheck: cancellationCheck
        )
        return DictatePreparedAudio(
            data: wav,
            processedDuration: processedDuration,
            originalDuration: originalDuration,
            frameLevelsDB: targetAudio.frameLevelsDB
        )
    }

    private func convertLoadedInput() throws {
        guard let converter, let outputBuffer else {
            throw DictateAudioProcessorError.conversionFailed(
                "The streaming converter was unavailable."
            )
        }

        let inputBuffer = self.inputBuffer
        let suppliedInput = OSAllocatedUnfairLock(initialState: false)
        var conversionCalls = 0
        while true {
            try cancellationCheck()
            conversionCalls += 1
            guard conversionCalls <= 64 else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter did not consume an input chunk."
                )
            }

            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(
                to: outputBuffer,
                error: &conversionError
            ) { _, inputStatus in
                let wasSupplied = suppliedInput.withLock { supplied in
                    defer { supplied = true }
                    return supplied
                }
                if !wasSupplied {
                    inputStatus.pointee = .haveData
                    return inputBuffer
                }
                inputStatus.pointee = .noDataNow
                return nil
            }
            let producedFrameCount = try appendConvertedOutput(from: outputBuffer)

            if status == .error || conversionError != nil {
                throw DictateAudioProcessorError.conversionFailed(
                    conversionError?.localizedDescription
                        ?? "AVAudioConverter reported an unknown error."
                )
            }
            switch status {
            case .inputRanDry:
                guard suppliedInput.withLock({ $0 }) else {
                    throw DictateAudioProcessorError.conversionFailed(
                        "AVAudioConverter did not request its input chunk."
                    )
                }
                return
            case .haveData:
                guard producedFrameCount > 0 else {
                    throw DictateAudioProcessorError.conversionFailed(
                        "AVAudioConverter made no progress."
                    )
                }
            case .endOfStream:
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter ended before capture was sealed."
                )
            case .error:
                break
            @unknown default:
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter returned an unknown status."
                )
            }
        }
    }

    private func drainEndOfStream() throws {
        guard let converter, let outputBuffer else { return }
        let didSignalEndOfStream = OSAllocatedUnfairLock(initialState: false)
        var conversionCalls = 0
        var noProgressCalls = 0

        while true {
            try cancellationCheck()
            conversionCalls += 1
            guard conversionCalls <= 64 else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter did not finish draining."
                )
            }

            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(
                to: outputBuffer,
                error: &conversionError
            ) { _, inputStatus in
                let wasSignalled = didSignalEndOfStream.withLock { signalled in
                    defer { signalled = true }
                    return signalled
                }
                if !wasSignalled {
                    inputStatus.pointee = .endOfStream
                } else {
                    inputStatus.pointee = .noDataNow
                }
                return nil
            }
            let producedFrameCount = try appendConvertedOutput(from: outputBuffer)

            if status == .error || conversionError != nil {
                throw DictateAudioProcessorError.conversionFailed(
                    conversionError?.localizedDescription
                        ?? "AVAudioConverter could not drain its tail."
                )
            }
            if status == .endOfStream {
                guard didSignalEndOfStream.withLock({ $0 }) else {
                    throw DictateAudioProcessorError.conversionFailed(
                        "AVAudioConverter ended without an end-of-stream signal."
                    )
                }
                return
            }
            if producedFrameCount > 0 {
                noProgressCalls = 0
            } else {
                noProgressCalls += 1
                guard noProgressCalls <= 2 else {
                    throw DictateAudioProcessorError.conversionFailed(
                        "AVAudioConverter stopped while draining its tail."
                    )
                }
            }
        }
    }

    @discardableResult
    private func appendConvertedOutput(
        from outputBuffer: AVAudioPCMBuffer
    ) throws -> Int {
        let count = Int(outputBuffer.frameLength)
        if count > 0 {
            guard let output = outputBuffer.floatChannelData?[0] else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter produced an unreadable output buffer."
                )
            }
            try collector.append(UnsafeBufferPointer(start: output, count: count))
        }
        return count
    }
}

private nonisolated final class DictateTargetPCMCollector {
    struct FinalizedAudio {
        let pcmData: Data
        let frameLevelsDB: [Double]
    }

    private static let normalizationTailSampleCount = 4_096
    private static let frameSampleCount = Int(
        DictateAudioProcessor.targetSampleRate
            * DictateAudioProcessor.vadFrameDuration
    )
    private static let maximumTargetSampleCount = Int(
        DictateAudioProcessor.maximumDuration
            * DictateAudioProcessor.targetSampleRate
    )

    private let sampleSink: DictateTargetSampleSink?
    private let cancellationCheck: () throws -> Void
    private var pcmData = Data()
    private var pendingTail: [Float] = []
    private var byteScratch: [UInt8] = []
    private var frameLevelsDB: [Double] = []
    private var currentFrameSumOfSquares = 0.0
    private var currentFrameSampleCount = 0
    private var receivedSampleCount = 0
    private var committedSampleCount = 0
    private var didFinish = false

    init(
        sampleSink: DictateTargetSampleSink?,
        cancellationCheck: @escaping () throws -> Void
    ) {
        self.sampleSink = sampleSink
        self.cancellationCheck = cancellationCheck
        pcmData.reserveCapacity(32_000)
        pendingTail.reserveCapacity(Self.normalizationTailSampleCount + 16_384)
        frameLevelsDB.reserveCapacity(
            (Self.maximumTargetSampleCount + Self.frameSampleCount - 1)
                / Self.frameSampleCount
        )
    }

    func append(_ samples: UnsafeBufferPointer<Float>) throws {
        try cancellationCheck()
        guard !didFinish,
              receivedSampleCount <= Self.maximumTargetSampleCount
                + Self.normalizationTailSampleCount - samples.count else {
            throw DictateAudioProcessorError.recordingTooLong
        }

        for index in samples.indices {
            if index.isMultiple(of: 65_536) {
                try cancellationCheck()
            }
            guard samples[index].isFinite else {
                throw DictateAudioProcessorError.invalidAudio
            }
        }

        pendingTail.append(contentsOf: samples)
        receivedSampleCount += samples.count
        let commitCount = max(
            0,
            pendingTail.count - Self.normalizationTailSampleCount
        )
        if commitCount > 0 {
            try commit(pendingTail.prefix(commitCount))
            pendingTail.removeFirst(commitCount)
        }
    }

    func finish(expectedSampleCount: Int) throws -> FinalizedAudio {
        try cancellationCheck()
        guard !didFinish else {
            throw DictateAudioProcessorError.encodingFailed(
                "The PCM collector was finalized more than once."
            )
        }
        didFinish = true
        guard expectedSampleCount > 0,
              expectedSampleCount <= Self.maximumTargetSampleCount else {
            throw DictateAudioProcessorError.recordingTooLong
        }

        let difference = expectedSampleCount - receivedSampleCount
        if difference < 0 {
            let removalCount = -difference
            guard removalCount <= pendingTail.count else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter produced too many frames."
                )
            }
            pendingTail.removeLast(removalCount)
        } else if difference > 0 {
            guard difference <= Self.normalizationTailSampleCount else {
                throw DictateAudioProcessorError.conversionFailed(
                    "AVAudioConverter produced too few frames."
                )
            }
            pendingTail.append(
                contentsOf: repeatElement(Float.zero, count: difference)
            )
        }

        try commit(pendingTail[...])
        pendingTail.removeAll(keepingCapacity: false)
        if currentFrameSampleCount > 0 {
            appendCurrentFrameLevel()
        }
        try cancellationCheck()

        guard committedSampleCount == expectedSampleCount,
              pcmData.count == expectedSampleCount * 2,
              frameLevelsDB.count
                == (expectedSampleCount + Self.frameSampleCount - 1)
                    / Self.frameSampleCount else {
            throw DictateAudioProcessorError.encodingFailed(
                "The PCM collector produced inconsistent lengths."
            )
        }
        return FinalizedAudio(
            pcmData: pcmData,
            frameLevelsDB: frameLevelsDB
        )
    }

    private func commit(_ samples: ArraySlice<Float>) throws {
        guard !samples.isEmpty else { return }
        let byteCount = samples.count * 2
        if byteScratch.count < byteCount {
            byteScratch = [UInt8](repeating: 0, count: byteCount)
        }

        var byteIndex = 0
        var processedSinceCancellationCheck = 0
        for sample in samples {
            if processedSinceCancellationCheck == 65_536 {
                try cancellationCheck()
                processedSinceCancellationCheck = 0
            }
            processedSinceCancellationCheck += 1

            let value = Self.pcm16(sample)
            let bits = UInt16(bitPattern: value)
            byteScratch[byteIndex] = UInt8(truncatingIfNeeded: bits)
            byteScratch[byteIndex + 1] = UInt8(truncatingIfNeeded: bits >> 8)
            byteIndex += 2

            let doubleSample = Double(sample)
            currentFrameSumOfSquares += doubleSample * doubleSample
            currentFrameSampleCount += 1
            if currentFrameSampleCount == Self.frameSampleCount {
                appendCurrentFrameLevel()
            }
        }

        byteScratch.withUnsafeBufferPointer { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            pcmData.append(baseAddress, count: byteCount)
        }
        committedSampleCount += samples.count
        guard committedSampleCount <= Self.maximumTargetSampleCount else {
            throw DictateAudioProcessorError.recordingTooLong
        }
        if let sampleSink {
            samples.withUnsafeBufferPointer(sampleSink)
        }
    }

    private func appendCurrentFrameLevel() {
        let rms = sqrt(
            currentFrameSumOfSquares / Double(currentFrameSampleCount)
        )
        frameLevelsDB.append(20 * log10(max(rms, 0.000_000_01)))
        currentFrameSumOfSquares = 0
        currentFrameSampleCount = 0
    }

    private static func pcm16(_ sample: Float) -> Int16 {
        if sample >= 1 {
            return .max
        }
        if sample <= -1 {
            return .min
        }
        if sample >= 0 {
            return Int16((Double(sample) * Double(Int16.max)).rounded())
        }
        return Int16((Double(sample) * 32_768).rounded())
    }
}
