import AudioToolbox
@preconcurrency import AVFoundation
import Foundation

/// Local-only synthetic benchmark. It performs no provider requests and does
/// not upload or persist its generated audio fixture.
@main
private enum DictateAudioBenchmark {
    private static let fixtureDuration: TimeInterval = 60

    static func main() async throws {
        print("Dictate audio preparation benchmark")
        print("Synthetic 60 s fixture only; timings are local processing measurements, not cloud/provider latency.")
        print("Incremental feed waits for each 750 ms worker chunk to isolate total work from work left at stop; it is not recording wall time.")

        for sampleRate in [16_000.0, 48_000.0] {
            let samples = makeSpeechLikeFixture(sampleRate: sampleRate)
            let raw = DictateRawAudio(samples: samples, sampleRate: sampleRate)

            let (formerFLAC, formerNanoseconds) = try measure {
                try FormerFLACPreparation.prepare(raw)
            }
            let (offlineWAV, offlineNanoseconds) = try measure {
                try DictateAudioProcessor.prepare(raw)
            }
            let incremental = try await benchmarkIncremental(
                samples: samples,
                sampleRate: sampleRate
            )
            precondition(
                incremental.audio.data == offlineWAV.data,
                "incremental and offline WAV output must be identical"
            )

            print("")
            print("Source: \(Int(sampleRate)) Hz, mono Float32, 60.000 s")
            print("  Former temp-file FLAC path: \(milliseconds(formerNanoseconds)) ms, \(formerFLAC.count) bytes")
            print("  Offline in-memory WAV:      \(milliseconds(offlineNanoseconds)) ms, \(offlineWAV.bytes) bytes")
            print("  Incremental WAV worker:     \(milliseconds(incremental.totalWorkerNanoseconds)) ms total serial-worker work")
            print("    work remaining at stop:   \(milliseconds(incremental.remainingWorkerNanoseconds)) ms")
            print("    stop-to-ready wall time:  \(milliseconds(incremental.stopToReadyNanoseconds)) ms")
            print("    file bytes:               \(incremental.audio.bytes)")
        }
    }

    private struct IncrementalResult {
        let audio: DictatePreparedAudio
        let totalWorkerNanoseconds: UInt64
        let remainingWorkerNanoseconds: UInt64
        let stopToReadyNanoseconds: UInt64
    }

    private static func benchmarkIncremental(
        samples: [Float],
        sampleRate: Double
    ) async throws -> IncrementalResult {
        let measurements = WorkerMeasurements()
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: fixtureDuration + 1,
            preparesIncrementally: true,
            testingHooks: .init(
                incrementalPreparationDidPerformWork: { nanoseconds in
                    measurements.record(nanoseconds: nanoseconds)
                }
            )
        )
        let chunkFrameCount = Int((sampleRate * 0.75).rounded(.up))
        var offset = 0
        var publishedChunkCount = 0
        while offset < samples.count {
            waitForSpareStorageIfNeeded(accumulator)
            let count = min(chunkFrameCount, samples.count - offset)
            let buffer = makeBuffer(
                samples: samples[offset..<(offset + count)],
                sampleRate: sampleRate
            )
            precondition(
                !accumulator.append(from: buffer),
                "benchmark capture unexpectedly hit a storage limit"
            )
            offset += count
            if count == chunkFrameCount {
                publishedChunkCount += 1
                measurements.waitForOperationCount(publishedChunkCount)
            }
        }

        measurements.markStopped()
        let stoppedAt = DispatchTime.now().uptimeNanoseconds
        let capture = accumulator.seal()
        let prepared = try await capture.prepare()
        let stopToReady = DispatchTime.now().uptimeNanoseconds - stoppedAt
        let worker = measurements.snapshot
        return IncrementalResult(
            audio: prepared,
            totalWorkerNanoseconds: worker.total,
            remainingWorkerNanoseconds: worker.afterStop,
            stopToReadyNanoseconds: stopToReady
        )
    }

    private static func waitForSpareStorageIfNeeded(
        _ accumulator: DictateAudioAccumulator
    ) {
        let deadline = DispatchTime.now() + .seconds(5)
        while accumulator.storageStatistics.spareChunkCount == 0 {
            precondition(
                DispatchTime.now() < deadline,
                "timed out waiting for benchmark storage refill"
            )
            Thread.sleep(forTimeInterval: 0.000_5)
        }
    }

    private static func makeSpeechLikeFixture(sampleRate: Double) -> [Float] {
        let count = Int(fixtureDuration * sampleRate)
        var samples: [Float] = []
        samples.reserveCapacity(count)
        for frame in 0..<count {
            let time = Double(frame) / sampleRate
            guard time >= 0.50, time < fixtureDuration - 0.50 else {
                samples.append(0)
                continue
            }
            let syllableEnvelope = 0.68
                + 0.32 * max(0, sin(2 * Double.pi * 3.1 * time))
            let voiced = sin(2 * Double.pi * 173 * time)
                + 0.38 * sin(2 * Double.pi * 346 * time)
                + 0.16 * sin(2 * Double.pi * 911 * time)
            samples.append(Float(0.105 * syllableEnvelope * voiced))
        }
        return samples
    }

    private static func makeBuffer(
        samples: ArraySlice<Float>,
        sampleRate: Double
    ) -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ), let channel = buffer.floatChannelData?[0] else {
            preconditionFailure("could not create benchmark input buffer")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, sample) in samples.enumerated() {
            channel[index] = sample
        }
        return buffer
    }

    private static func measure<Value>(
        _ operation: () throws -> Value
    ) rethrows -> (Value, UInt64) {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let value = try operation()
        return (value, DispatchTime.now().uptimeNanoseconds - startedAt)
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> String {
        String(format: "%.2f", Double(nanoseconds) / 1_000_000)
    }

    private final class WorkerMeasurements: @unchecked Sendable {
        private let condition = NSCondition()
        private var stopped = false
        private var totalNanoseconds: UInt64 = 0
        private var afterStopNanoseconds: UInt64 = 0
        private var operationCount = 0

        func markStopped() {
            condition.lock()
            stopped = true
            condition.unlock()
        }

        func record(nanoseconds: UInt64) {
            condition.lock()
            totalNanoseconds += nanoseconds
            if stopped {
                afterStopNanoseconds += nanoseconds
            }
            operationCount += 1
            condition.broadcast()
            condition.unlock()
        }

        func waitForOperationCount(_ expectedCount: Int) {
            let deadline = Date().addingTimeInterval(5)
            condition.lock()
            while operationCount < expectedCount, condition.wait(until: deadline) {
                // The worker signals after each measured chunk.
            }
            let completed = operationCount >= expectedCount
            condition.unlock()
            precondition(completed, "timed out waiting for incremental worker")
        }

        var snapshot: (total: UInt64, afterStop: UInt64) {
            condition.lock()
            defer { condition.unlock() }
            return (totalNanoseconds, afterStopNanoseconds)
        }
    }
}

/// Benchmark-only copy of the former full-buffer resample + adaptive VAD +
/// temporary AVAudioFile FLAC path. Production contains no FLAC compatibility.
private enum FormerFLACPreparation {
    private static let targetSampleRate = 16_000.0
    private static let frameSampleCount = 320
    private static let paddingSampleCount = 2_400

    static func prepare(_ raw: DictateRawAudio) throws -> Data {
        let resampled = try resample(
            raw.samples,
            sourceSampleRate: raw.sampleRate
        )
        let speechRange = try speechRange(in: resampled)
        return try encodeFLAC(samples: resampled[speechRange])
    }

    private static func resample(
        _ samples: [Float],
        sourceSampleRate: Double
    ) throws -> [Float] {
        if abs(sourceSampleRate - targetSampleRate) <= 0.001 {
            return samples
        }
        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceSampleRate,
            channels: 1,
            interleaved: false
        ), let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: targetFormat),
           let sourceBuffer = AVAudioPCMBuffer(
               pcmFormat: sourceFormat,
               frameCapacity: AVAudioFrameCount(samples.count)
           ) else {
            throw DictateAudioProcessorError.conversionFailed(
                "former benchmark converter initialization failed"
            )
        }
        converter.sampleRateConverterQuality = .max
        sourceBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            sourceBuffer.floatChannelData?[0].update(
                from: source.baseAddress!,
                count: samples.count
            )
        }

        let expectedCount = Int(
            (Double(samples.count) * targetSampleRate / sourceSampleRate).rounded()
        )
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: AVAudioFrameCount(expectedCount + 4_096)
        ) else {
            throw DictateAudioProcessorError.conversionFailed(
                "former benchmark output buffer initialization failed"
            )
        }
        var suppliedInput = false
        var output: [Float] = []
        output.reserveCapacity(expectedCount)
        while true {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(
                to: outputBuffer,
                error: &conversionError
            ) { _, inputStatus in
                if !suppliedInput {
                    suppliedInput = true
                    inputStatus.pointee = .haveData
                    return sourceBuffer
                }
                inputStatus.pointee = .endOfStream
                return nil
            }
            if let converted = outputBuffer.floatChannelData?[0],
               outputBuffer.frameLength > 0 {
                output.append(contentsOf: UnsafeBufferPointer(
                    start: converted,
                    count: Int(outputBuffer.frameLength)
                ))
            }
            if status == .error || conversionError != nil {
                throw conversionError ?? DictateAudioProcessorError.conversionFailed(
                    "former benchmark conversion failed"
                )
            }
            if status == .endOfStream { break }
        }
        if output.count > expectedCount {
            output.removeLast(output.count - expectedCount)
        } else if output.count < expectedCount {
            output.append(contentsOf: repeatElement(0, count: expectedCount - output.count))
        }
        return output
    }

    private static func speechRange(in samples: [Float]) throws -> Range<Int> {
        let frameCount = (samples.count + frameSampleCount - 1) / frameSampleCount
        var levels: [Double] = []
        levels.reserveCapacity(frameCount)
        for frame in 0..<frameCount {
            let start = frame * frameSampleCount
            let end = min(start + frameSampleCount, samples.count)
            var sum = 0.0
            for sample in samples[start..<end] {
                sum += Double(sample) * Double(sample)
            }
            let rms = sqrt(sum / Double(end - start))
            levels.append(20 * log10(max(rms, 0.000_000_01)))
        }

        let edgeFrameCount = min(levels.count, 8)
        var edges = Array(levels.prefix(edgeFrameCount))
        let trailingStart = max(edgeFrameCount, levels.count - edgeFrameCount)
        if trailingStart < levels.count {
            edges.append(contentsOf: levels[trailingStart...])
        }
        let peak = levels.max() ?? -.infinity
        guard peak >= -55 else {
            throw DictateAudioProcessorError.noMeaningfulSpeech
        }
        let sortedEdges = edges.sorted()
        let noiseIndex = min(
            sortedEdges.count - 1,
            Int(Double(sortedEdges.count - 1) * 0.20)
        )
        let noiseThreshold = max(-55, min(-35, sortedEdges[noiseIndex] + 10))
        let threshold = min(noiseThreshold, max(-55, peak - 8))
        let continuationThreshold = threshold - 5

        var firstSpeechFrame: Int?
        var lastSpeechFrame: Int?
        var runStart: Int?
        var strongFrames = 0
        var belowFrames = 0
        var lastActive: Int?
        for (frame, level) in levels.enumerated() {
            if level >= threshold {
                if runStart == nil {
                    runStart = frame
                    strongFrames = 0
                }
                strongFrames += 1
                belowFrames = 0
                lastActive = frame
            } else if runStart != nil, level >= continuationThreshold {
                belowFrames = 0
                lastActive = frame
            } else if runStart != nil {
                belowFrames += 1
                if belowFrames > 2 {
                    runStart = nil
                    strongFrames = 0
                    belowFrames = 0
                    lastActive = nil
                }
            }
            if strongFrames >= 5, let runStart, let lastActive {
                if firstSpeechFrame == nil { firstSpeechFrame = runStart }
                lastSpeechFrame = lastActive
            }
        }
        guard let firstSpeechFrame, let lastSpeechFrame else {
            throw DictateAudioProcessorError.noMeaningfulSpeech
        }
        let start = max(
            0,
            firstSpeechFrame * frameSampleCount - paddingSampleCount
        )
        let end = min(
            samples.count,
            (lastSpeechFrame + 1) * frameSampleCount + paddingSampleCount
        )
        return start..<end
    }

    private static func encodeFLAC(samples: ArraySlice<Float>) throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "super-dictate-former-flac-benchmark-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("prepared.flac")
        try writeFLAC(samples: samples, to: url)
        return try Data(contentsOf: url)
    }

    private static func writeFLAC(
        samples: ArraySlice<Float>,
        to url: URL
    ) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: targetSampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitDepthHintKey: 16,
            AVEncoderAudioQualityKey: AVAudioQuality.max.rawValue,
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(samples.count)
        ) else {
            throw DictateAudioProcessorError.encodingFailed(
                "former benchmark FLAC buffer initialization failed"
            )
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData?[0].update(
                from: source.baseAddress!,
                count: samples.count
            )
        }
        try file.write(from: buffer)
    }
}
