import Foundation

enum SuperLog { static func info(_ message: String) {} }

@main
private enum DictateCohereChunkedSessionTests {
    static let rate = DictateCohereChunkedSession.sampleRate

    static func main() async throws {
        try await shortRecordingHasNoBlocks()
        try await longRecordingMatchesCohereExactSplit()
        try await multiChunkNinetySecondRecordingPreservesOrderAndProgress()
        try await silentTailIsSkipped()
        try await cancelStopsSession()
        print("Dictate Cohere chunked session tests passed")
    }

    private static func shortRecordingHasNoBlocks() async throws {
        let recorder = PCMRecorder()
        let session = DictateCohereChunkedSession { pcm, phase in
            recorder.record(pcm: pcm, phase: phase)
        }
        // Exactly 35.0 s must not split (same boundary as Engine.split).
        let audio = [Float](repeating: 0.1, count: 35 * rate)
        feed(audio, to: session)
        precondition(!session.hasBlocks, "a 35.0 s recording must stay single-chunk")
        session.cancel()
    }

    private static func longRecordingMatchesCohereExactSplit() async throws {
        // 52 s of speech with a quiet gap placed at 32.4 s (inside [30 s, 35 s]).
        var audio = [Float](repeating: 0.1, count: 52 * rate)
        let quietStart = Int(32.4 * Double(rate))
        for i in quietStart..<(quietStart + 3_200) {
            audio[i] = 0.001
        }
        let recorder = PCMRecorder()
        let reports = Reports()
        let session = DictateCohereChunkedSession(
            transcribe: { pcm, phase in recorder.record(pcm: pcm, phase: phase) },
            onProgress: { reports.append($0) }
        )
        feed(audio, to: session)
        precondition(session.hasBlocks, "a 52 s recording must emit chunk 1 while recording")
        let joined = try await session.finish()

        let entries = recorder.entries
        precondition(entries.count == 2, "expected 2 chunks, got \(entries.count)")
        precondition(entries[0].phase == "chunk" && entries[1].phase == "tail", "phases should be chunk then tail")
        precondition(entries[0].samples + entries[1].samples == audio.count, "chunks must cover all samples")

        // Verify exact split matches Engine.split reference formula.
        let expectedSplit = referenceEngineSplit(audio)
        precondition(expectedSplit.count == 2, "reference split should produce 2 chunks")
        precondition(entries[0].samples == expectedSplit[0].count,
                     "chunk 1 length \(entries[0].samples) != Engine.split \(expectedSplit[0].count)")
        precondition(entries[1].samples == expectedSplit[1].count,
                     "chunk 2 length \(entries[1].samples) != Engine.split \(expectedSplit[1].count)")
        precondition(joined == "chunk1 chunk2", "unexpected joined text: \(joined)")
        precondition(reports.values == ["chunk1"], "progress should report non-tail chunks only: \(reports.values)")
    }

    private static func multiChunkNinetySecondRecordingPreservesOrderAndProgress() async throws {
        var audio = [Float](repeating: 0.08, count: 90 * rate)
        // Put quiet dips around 31.5 s and 63.0 s.
        for center in [31.5, 63.0] {
            let s = Int(center * Double(rate))
            for i in s..<(s + 3_200) { audio[i] = 0.0005 }
        }
        let recorder = PCMRecorder()
        let reports = Reports()
        let session = DictateCohereChunkedSession(
            transcribe: { pcm, phase in recorder.record(pcm: pcm, phase: phase) },
            onProgress: { reports.append($0) }
        )
        feed(audio, to: session)
        precondition(session.hasBlocks)
        let joined = try await session.finish()
        let expected = referenceEngineSplit(audio)
        let entries = recorder.entries
        precondition(entries.count == expected.count && entries.count == 3, "expected 3 chunks, got \(entries.count)")
        for (idx, slice) in expected.enumerated() {
            precondition(entries[idx].samples == slice.count, "chunk \(idx) mismatch: \(entries[idx].samples) vs \(slice.count)")
        }
        precondition(entries.map(\.phase) == ["chunk", "chunk", "tail"])
        precondition(joined == "chunk1 chunk2 chunk3")
        precondition(reports.values == ["chunk1", "chunk1 chunk2"])
    }

    private static func silentTailIsSkipped() async throws {
        // 34 s speech + 4 s digital silence -> chunk 1 emitted around 34 s, tail is pure silence and skipped.
        var audio = [Float](repeating: 0.1, count: 38 * rate)
        for i in (34 * rate)..<(38 * rate) { audio[i] = 0 }
        let recorder = PCMRecorder()
        let session = DictateCohereChunkedSession { pcm, phase in
            recorder.record(pcm: pcm, phase: phase)
        }
        feed(audio, to: session)
        precondition(session.hasBlocks)
        let joined = try await session.finish()
        precondition(recorder.entries.count == 1, "silent tail should not be transcribed; got \(recorder.entries.count)")
        precondition(joined == "chunk1")
    }

    private static func cancelStopsSession() async throws {
        let session = DictateCohereChunkedSession { _, _ in
            try await Task.sleep(for: .seconds(5))
            return "late"
        }
        let audio = [Float](repeating: 0.1, count: 36 * rate)
        feed(audio, to: session)
        precondition(session.hasBlocks)
        session.cancel()
        do {
            _ = try await session.finish()
            preconditionFailure("cancelled session should throw or finish cancelled")
        } catch is CancellationError {
            // Expected.
        }
    }

    // Mirrors CohereMetalWorker/Engine.swift Engine.split verbatim.
    private static func referenceEngineSplit(_ audio: [Float]) -> [ArraySlice<Float>] {
        let chunk = 35 * rate, context = 5 * rate, win = 1_600
        var out: [ArraySlice<Float>] = []
        var idx = 0
        while idx < audio.count {
            if idx + chunk >= audio.count { out.append(audio[idx...]); break }
            let start = max(idx, idx + chunk - context), end = min(idx + chunk, audio.count)
            var split = idx + chunk
            if end > start {
                if end - start <= win {
                    split = (start + end) / 2
                } else {
                    var best = Float.infinity
                    split = start
                    var i = 0
                    while i < end - start - win {
                        var e: Float = 0
                        for j in 0..<win { let v = audio[start + i + j]; e += v * v }
                        e = (e / Float(win)).squareRoot()
                        if e < best { best = e; split = start + i }
                        i += win
                    }
                }
            }
            split = max(idx + 1, min(split, audio.count))
            out.append(audio[idx..<split])
            idx = split
        }
        return out
    }

    private static func feed(_ audio: [Float], to session: DictateCohereChunkedSession) {
        let step = Int(0.75 * Double(rate))
        var offset = 0
        while offset < audio.count {
            let end = min(offset + step, audio.count)
            audio[offset..<end].withUnsafeBufferPointer { session.append($0) }
            offset = end
        }
    }

    private final class PCMRecorder: @unchecked Sendable {
        struct Entry { let samples: Int; let phase: String }
        private let lock = NSLock()
        private var stored: [Entry] = []
        var entries: [Entry] { lock.withLock { stored } }
        func record(pcm: Data, phase: String) -> String {
            precondition(pcm.count.isMultiple(of: 4), "PCM must be Float32")
            return lock.withLock {
                stored.append(Entry(samples: pcm.count / 4, phase: phase))
                return "chunk\(stored.count)"
            }
        }
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] { lock.withLock { stored } }
        func append(_ value: String) { lock.withLock { stored.append(value) } }
    }
}
