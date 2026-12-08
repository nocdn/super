import Foundation

/// Background chunking session for long (>35 s) Cohere Metal dictations.
///
/// Recordings up to 35 s never emit a block (`hasBlocks == false`), so release
/// runs the whole-recording path untouched. Once pending audio crosses 35 s,
/// each block is cut at the exact same quietest 100 ms window inside `[30 s, 35 s]`
/// that `CohereMetalWorker`'s `Engine.split` uses, and transcribed in the
/// background as raw Float32 PCM while recording continues. Release then pays
/// only for the remaining tail.
nonisolated final class DictateCohereChunkedSession: DictateLocalAudioSession, @unchecked Sendable {
    typealias BlockTranscriber = @Sendable (_ pcm: Data, _ phase: String) async throws -> String
    typealias ProgressHandler = @Sendable (String) -> Void

    static let sampleRate = Int(DictateAudioProcessor.targetSampleRate)
    /// Matches Cohere's `max_clip_s = 35`, `overlap_s = 5`, `min_energy_window = 1600`.
    static let chunkSamples = 35 * sampleRate
    static let contextSamples = 5 * sampleRate
    static let energyWindowSamples = 1_600
    private static let minimumTailSamples = 320
    private static let speechFloorDB = -55.0
    private static let frameSamples = sampleRate / 50 // 20 ms

    private struct Block: Sendable {
        let index: Int
        let sampleCount: Int
        let pcm: Data
        let isTail: Bool
    }

    private let lock = NSLock()
    private var samples: [Float] = []
    private var blockStart = 0
    private var blockCount = 0
    private var isClosed = false

    private let blockContinuation: AsyncStream<Block>.Continuation
    private let worker: Task<[String], Error>

    init(
        transcribe: @escaping BlockTranscriber,
        onProgress: ProgressHandler? = nil
    ) {
        let (stream, continuation) = AsyncStream<Block>.makeStream()
        blockContinuation = continuation
        samples.reserveCapacity(Self.sampleRate * 40)
        worker = Task.detached(priority: .userInitiated) {
            var texts: [String] = []
            for await block in stream {
                try Task.checkCancellation()
                let started = ContinuousClock.now
                let text = try await transcribe(block.pcm, block.isTail ? "tail" : "chunk")
                let milliseconds = (ContinuousClock.now - started) / .milliseconds(1)
                let seconds = Double(block.sampleCount) / Double(Self.sampleRate)
                Task { @MainActor in
                    SuperLog.info(
                        "Dictate Cohere block transcribed; block=\(block.index); phase=\(block.isTail ? "tail" : "chunk"); audioSeconds=\(String(format: "%.2f", seconds)); milliseconds=\(Int(milliseconds)); characters=\(text.count)"
                    )
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    texts.append(trimmed)
                    if !block.isTail {
                        onProgress?(DictateLocalChunkedTranscription.join(texts))
                    }
                }
            }
            return texts
        }
    }

    deinit {
        cancel()
    }

    func append(_ newSamples: UnsafeBufferPointer<Float>) {
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        samples.append(contentsOf: newSamples)
        var ready: [Block] = []
        while let split = Self.splitPoint(in: samples, from: blockStart) {
            let range = blockStart..<split
            blockStart = split
            if !samples[range].allSatisfy({ $0 == 0 }) {
                blockCount += 1
                ready.append(Block(
                    index: blockCount,
                    sampleCount: range.count,
                    pcm: Self.floatPCM(samples[range]),
                    isTail: false
                ))
            }
        }
        lock.unlock()
        for block in ready {
            blockContinuation.yield(block)
        }
    }

    var hasBlocks: Bool {
        lock.lock()
        defer { lock.unlock() }
        return blockCount > 0
    }

    func finish() async throws -> String {
        if let tail = closeAndTakeTail() {
            blockContinuation.yield(tail)
        }
        blockContinuation.finish()
        let texts = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { [worker] in
            worker.cancel()
        }
        return DictateLocalChunkedTranscription.join(texts)
    }

    func cancel() {
        lock.withLock { isClosed = true }
        blockContinuation.finish()
        worker.cancel()
    }

    /// Computes Cohere's exact `Engine.split` cut point once pending audio exceeds `chunkSamples` (35 s).
    /// Returns `nil` while `samples.count - start <= chunkSamples`.
    static func splitPoint(in samples: [Float], from start: Int) -> Int? {
        guard start + chunkSamples < samples.count else { return nil }
        let searchStart = max(start, start + chunkSamples - contextSamples)
        let searchEnd = min(start + chunkSamples, samples.count)
        let win = energyWindowSamples
        var split = start + chunkSamples
        if searchEnd > searchStart {
            if searchEnd - searchStart <= win {
                split = (searchStart + searchEnd) / 2
            } else {
                var best = Float.infinity
                split = searchStart
                var i = 0
                while i < searchEnd - searchStart - win {
                    var e: Float = 0
                    for j in 0..<win {
                        let v = samples[searchStart + i + j]
                        e += v * v
                    }
                    e = (e / Float(win)).squareRoot()
                    if e < best {
                        best = e
                        split = searchStart + i
                    }
                    i += win
                }
            }
        }
        return max(start + 1, min(split, samples.count))
    }

    private func closeAndTakeTail() -> Block? {
        lock.lock()
        defer { lock.unlock() }
        isClosed = true
        let range = blockStart..<samples.count
        guard range.count >= Self.minimumTailSamples,
              Self.containsSpeech(samples[range]) else { return nil }
        blockCount += 1
        return Block(
            index: blockCount,
            sampleCount: range.count,
            pcm: Self.floatPCM(samples[range]),
            isTail: true
        )
    }

    private static func containsSpeech(_ slice: ArraySlice<Float>) -> Bool {
        var idx = slice.startIndex
        while idx < slice.endIndex {
            let end = min(idx + frameSamples, slice.endIndex)
            var sumSq = 0.0
            for i in idx..<end {
                let v = Double(slice[i])
                sumSq += v * v
            }
            let db = 10 * log10(max(sumSq / Double(end - idx), 1e-16))
            if db >= speechFloorDB { return true }
            idx = end
        }
        return false
    }

    static func floatPCM(_ slice: ArraySlice<Float>) -> Data {
        slice.withUnsafeBytes { Data($0) }
    }
}
