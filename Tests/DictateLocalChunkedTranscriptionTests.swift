import Foundation

// Keeps test runs out of the app's real log file.
enum SuperLog { static func info(_ message: String) {} }

@main
private enum DictateLocalChunkedTranscriptionTests {
    static let rate = DictateLocalChunkedTranscription.sampleRate

    static func main() async throws {
        try await cutsAtPausesAndKeepsOrder()
        try await reportsProgressForRecordedBlocksOnly()
        try await forcesCutWithoutPauses()
        try await barkKeepsLongBlocks()
        try await barkForcesCutWithoutPauses()
        try await shortDictationHasNoBlocks()
        try await failedBlockSurfacesFromFinish()
        try await cancelStopsTranscription()
        try await speculationBuildsOnQueuedBlocks()
        speechAfterReleaseIsDetected()
        resampleConvertsToSixteenKilohertz()
        joinSkipsEmptyBlocks()
        wavHeaderMatchesSamples()
        print("Dictate local chunked transcription tests passed")
    }

    /// 2.5 s phrases separated by 0.4 s pauses: blocks are cut inside a
    /// pause, between 4 and 11 s long, and their texts come back in order.
    private static func cutsAtPausesAndKeepsOrder() async throws {
        let phrase = 2.5
        let pause = 0.4
        let audio = speech(phrases: 9, phrase: phrase, pause: pause)
        let recorder = BlockRecorder()
        let chunks = DictateLocalChunkedTranscription { wav in
            recorder.transcribe(wav)
        }
        feed(audio, to: chunks)
        precondition(chunks.hasBlocks, "a 26 s dictation must be cut into blocks")
        let text = try await chunks.finish()
        let lengths = recorder.blockSampleCounts
        precondition(lengths.reduce(0, +) == audio.count, "blocks must cover the whole recording")
        precondition(lengths.count >= 3, "expected at least three blocks, got \(lengths.count)")
        var start = 0
        for length in lengths.dropLast() {
            let seconds = Double(length) / Double(rate)
            precondition(seconds >= 4 && seconds <= 11, "block of \(seconds) s")
            let end = start + length
            let positionInCycle = (Double(end) / Double(rate))
                .truncatingRemainder(dividingBy: phrase + pause)
            precondition(
                positionInCycle >= phrase && positionInCycle <= phrase + pause,
                "cut at \(Double(end) / Double(rate)) s is not inside a pause"
            )
            start = end
        }
        let expected = (1...lengths.count).map { "block\($0)" }.joined(separator: " ")
        precondition(text == expected, "\(text) != \(expected)")
    }

    /// Each block cut while recording reports the transcript so far, in
    /// order; the tail cut at release does not.
    private static func reportsProgressForRecordedBlocksOnly() async throws {
        let audio = speech(phrases: 9, phrase: 2.5, pause: 0.4)
        let recorder = BlockRecorder()
        let reports = Reports()
        let chunks = DictateLocalChunkedTranscription(
            transcribe: { wav in recorder.transcribe(wav) },
            onProgress: { reports.append($0) }
        )
        feed(audio, to: chunks)
        let text = try await chunks.finish()
        let blocks = recorder.blockSampleCounts.count
        let expected = (1..<blocks).map { (1...$0).map { "block\($0)" }.joined(separator: " ") }
        precondition(reports.values == expected, "\(reports.values) != \(expected)")
        precondition(text.hasPrefix(expected.last ?? ""), "the final text must continue the last report")
    }

    private final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var values: [String] { lock.withLock { stored } }
        func append(_ value: String) { lock.withLock { stored.append(value) } }
    }

    /// Continuous speech without pauses (after a quiet lead-in that sets
    /// the noise floor) still yields a block by about 11 s.
    private static func forcesCutWithoutPauses() async throws {
        let audio = tone(seconds: 1, amplitude: 0.0005) + tone(seconds: 25, amplitude: 0.1)
        let recorder = BlockRecorder()
        let chunks = DictateLocalChunkedTranscription { wav in
            recorder.transcribe(wav)
        }
        feed(audio, to: chunks)
        _ = try await chunks.finish()
        let lengths = recorder.blockSampleCounts
        precondition(lengths.count >= 2)
        for length in lengths.dropLast() {
            let seconds = Double(length) / Double(rate)
            precondition(seconds >= 10 && seconds <= 11.8, "forced block of \(seconds) s")
        }
    }

    private static func shortDictationHasNoBlocks() async throws {
        let recorder = BlockRecorder()
        let chunks = DictateLocalChunkedTranscription { wav in
            recorder.transcribe(wav)
        }
        feed(speech(phrases: 2, phrase: 2.5, pause: 0.4), to: chunks)
        precondition(!chunks.hasBlocks, "a 5.8 s dictation must not be cut")
        chunks.cancel()
    }

    private static func barkKeepsLongBlocks() async throws {
        let recorder = BlockRecorder()
        let chunks = DictateLocalChunkedTranscription(blockSizing: .bark) { wav in recorder.transcribe(wav) }
        let short = speech(phrases: 8, phrase: 2.5, pause: 0.4)
        feed(short, to: chunks)
        precondition(!chunks.hasBlocks, "Bark must retain context for recordings shorter than 25 s")
        let rest = speech(phrases: 16, phrase: 2.5, pause: 0.4)
        feed(rest, to: chunks)
        _ = try await chunks.finish()
        let lengths = recorder.blockSampleCounts
        precondition(lengths.count >= 3)
        precondition(lengths.reduce(0, +) == short.count + rest.count, "Bark must retain all audio")
        for length in lengths.dropLast() {
            let seconds = Double(length) / Double(rate)
            precondition(seconds >= 25 && seconds <= 32.75, "Bark block of \(seconds) s")
        }
    }

    private static func barkForcesCutWithoutPauses() async throws {
        // An old pause at the start must never split Bark into short blocks.
        let audio = tone(seconds: 5, amplitude: 0.1)
            + tone(seconds: 0.5, amplitude: 0.0005)
            + tone(seconds: 64, amplitude: 0.1)
        let recorder = BlockRecorder()
        let chunks = DictateLocalChunkedTranscription(blockSizing: .bark) { wav in recorder.transcribe(wav) }
        feed(audio, to: chunks)
        _ = try await chunks.finish()
        let lengths = recorder.blockSampleCounts
        precondition(lengths.count >= 3)
        precondition(lengths.reduce(0, +) == audio.count)
        for length in lengths.dropLast() {
            let seconds = Double(length) / Double(rate)
            precondition(seconds >= 31 && seconds <= 32.75, "Bark forced block of \(seconds) s")
        }
    }

    private struct BlockFailure: Error {}

    private static func failedBlockSurfacesFromFinish() async throws {
        let chunks = DictateLocalChunkedTranscription { _ in throw BlockFailure() }
        feed(tone(seconds: 15, amplitude: 0.1), to: chunks)
        do {
            _ = try await chunks.finish()
            preconditionFailure("a failed block must fail finish()")
        } catch is BlockFailure {
            // Expected: the caller falls back to the whole recording.
        }
    }

    private static func cancelStopsTranscription() async throws {
        let recorder = BlockRecorder()
        let chunks = DictateLocalChunkedTranscription { wav in
            recorder.transcribe(wav)
        }
        chunks.cancel()
        feed(tone(seconds: 15, amplitude: 0.1), to: chunks)
        precondition(!chunks.hasBlocks, "a cancelled transcription must ignore audio")
    }

    /// At release, the early transcript is the queued blocks' text plus the
    /// tail, without closing the transcription.
    private static func speculationBuildsOnQueuedBlocks() async throws {
        let audio = speech(phrases: 5, phrase: 2.5, pause: 0.4)
        let recorder = BlockRecorder()
        let chunks = DictateLocalChunkedTranscription { wav in recorder.transcribe(wav) }
        feed(audio, to: chunks)
        let point = chunks.speculationPoint()
        precondition(point.blocks >= 1 && point.sample > 0)
        let tail = Array(audio[point.sample...])
        let text = try await chunks.speculativeTranscript(at: point, tail: tail)
        let expected = (1...(point.blocks + 1)).map { "block\($0)" }.joined(separator: " ")
        precondition(text == expected, "\(text) != \(expected)")
        // Still open: the normal finish works afterwards.
        _ = try await chunks.finish()
    }

    private static func speechAfterReleaseIsDetected() {
        let quiet = DictateLocalChunkedTranscription { _ in "" }
        let spoken = speech(phrases: 3, phrase: 2.5, pause: 0.4)
        feed(spoken + tone(seconds: 0.1, amplitude: 0.0005), to: quiet)
        precondition(!quiet.hasSpeech(from: spoken.count), "silence after release is not speech")
        let click = DictateLocalChunkedTranscription { _ in "" }
        feed(spoken + tone(seconds: 0.02, amplitude: 0.1) + tone(seconds: 0.08, amplitude: 0.0005), to: click)
        precondition(!click.hasSpeech(from: spoken.count), "a 20 ms click is not speech")
        let talking = DictateLocalChunkedTranscription { _ in "" }
        feed(spoken + tone(seconds: 0.1, amplitude: 0.1), to: talking)
        precondition(talking.hasSpeech(from: spoken.count), "words after release are speech")
    }

    private static func resampleConvertsToSixteenKilohertz() {
        let input = (0..<48_000).map { Float(sin(Double($0) * 0.05)) * 0.1 }
        guard let output = DictateLocalChunkedTranscription.resample(input, from: 48_000) else {
            preconditionFailure("resampling failed")
        }
        precondition(abs(output.count - 16_000) <= 64, "1 s at 48 kHz must give ~16,000 samples, got \(output.count)")
    }

    private static func joinSkipsEmptyBlocks() {
        let joined = DictateLocalChunkedTranscription.join([" Hello there. ", "", "  ", "How are you?"])
        precondition(joined == "Hello there. How are you?", joined)
    }

    private static func wavHeaderMatchesSamples() {
        let wav = DictateLocalChunkedTranscription.wav([0, 1, -1, 0.5][...])
        precondition(wav.count == 44 + 8)
        precondition(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        let pcm = wav.dropFirst(44).withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        precondition(pcm == [0, 32_767, -32_768, 16_384], "\(pcm)")
    }

    // MARK: - Fixtures

    /// Feeds 0.75 s runs, as the incremental preparation commits them.
    private static func feed(_ audio: [Float], to chunks: DictateLocalChunkedTranscription) {
        let run = rate * 3 / 4
        var offset = 0
        audio.withUnsafeBufferPointer { buffer in
            while offset < audio.count {
                let count = min(run, audio.count - offset)
                chunks.append(UnsafeBufferPointer(rebasing: buffer[offset..<(offset + count)]))
                offset += count
            }
        }
    }

    private static func speech(phrases: Int, phrase: Double, pause: Double) -> [Float] {
        var audio: [Float] = []
        for _ in 0..<phrases {
            audio += tone(seconds: phrase, amplitude: 0.1)
            audio += tone(seconds: pause, amplitude: 0.0005)
        }
        return audio
    }

    private static func tone(seconds: Double, amplitude: Float) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { index in
            amplitude * Float(sin(Double(index) * 2 * .pi * 197 / Double(rate)))
        }
    }
}

private final class BlockRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [Int] = []

    var blockSampleCounts: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return counts
    }

    func transcribe(_ wav: Data) -> String {
        lock.lock()
        defer { lock.unlock() }
        counts.append((wav.count - 44) / 2)
        return "block\(counts.count)"
    }
}
