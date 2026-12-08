import AudioToolbox
@preconcurrency import AVFoundation
import Foundation

@main
private enum DictateAudioProcessorTests {
    static func main() async throws {
        accumulatorDownmixesAndCapsCapture()
        sealSnapshotsLimitReachedAfterWaitingForAppend()
        sealWaitsForAcceptedBufferDeliveryAndStopsLaterDelivery()
        chunkRolloverUsesSpareAndRefillsOffCallback()
        try sparePoolExhaustionFailsClosed()
        try sealedCaptureTransfersAudioOnlyOnce()
        try await preservesOriginalAudioAcrossPreparation()
        try await cappedRecordingsKeepRecoveryAudioAfterFailureOrCancellation()
        try preparesFullTenMinuteRecording()
        unsupportedCaptureSampleRatesFailClosedWithoutTrapping()
        try acceptsQuietContinuousSpeechWithoutEdgeSilence()
        try wavHeaderUsesPCM16AndClipsSamples()
        try trimsOnlyEdgeSilenceAndProducesReadableWAV()
        try await incrementalMatchesOfflineAcrossAwkwardBoundaries()
        copiesWrittenSamplesWhileCapturing()
        try preparedAudioDetectsTrailingSpeechAfterRelease()
        await incrementalSilenceIsRejected()
        await cancellationReleasesIncrementalWorkerSafely()
        rejectsShortTransient()
        rejectsSilence()
        rejectsNonfiniteSamples()
        rejectsOverlongMetadataWithoutAllocatingTenMinutes()
        print("Dictate audio processor tests passed")
    }

    private static func preservesOriginalAudioAcrossPreparation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("super-original-audio-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for rate in [16_000.0, 44_100.0, 48_000.0] {
            var samples = (0..<Int(rate * 2)).map { frame -> Float in
                let time = Double(frame) / rate
                return time < 0.3 || time > 1.7 ? 0 : Float(sin(time * 2 * .pi * 173)) * 0.2
            }
            // Values a PCM16/transcoded archive would quantize, clip, or lose.
            samples[0] = -0.0
            samples[1] = Float(bitPattern: 1)
            samples[Int(rate)] = 1.25
            samples[Int(rate) + 1] = -1.25
            let reference = try DictateAudioProcessor.prepare(DictateRawAudio(samples: samples, sampleRate: rate))
            for incremental in [false, true] {
                let accumulator = DictateAudioAccumulator(sampleRate: rate, preparesIncrementally: incremental)
                for start in stride(from: 0, to: samples.count, by: 1_024) {
                    let end = min(samples.count, start + 1_024)
                    precondition(!accumulator.append(from: makeMonoBuffer(samples: samples[start..<end], sampleRate: rate)))
                }
                let capture = accumulator.seal()
                let original = try capture.retainOriginalAudio()
                let url = directory.appendingPathComponent("\(Int(rate))-\(incremental).wav")
                let writing = Task.detached { try original.writeWAV(to: url) }
                let prepared = try await capture.prepare()
                try await writing.value
                precondition(prepared.data == reference.data, "archiving must not change recognizer input")
                // Read again after preparation released/consumed its chunks.
                try original.writeWAV(to: url)
                let file = try AVAudioFile(forReading: url)
                precondition(file.fileFormat.sampleRate == rate && file.length == samples.count)
                precondition(file.fileFormat.commonFormat == .pcmFormatFloat32)
                let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
                var offset = 0
                while file.framePosition < file.length {
                    try file.read(into: buffer)
                    precondition(buffer.frameLength > 0)
                    let actual = buffer.floatChannelData![0]
                    for index in 0..<Int(buffer.frameLength) {
                        precondition(actual[index].bitPattern == samples[offset + index].bitPattern, "original WAV must preserve every Float32 sample")
                    }
                    offset += Int(buffer.frameLength)
                }
                precondition(offset == samples.count)
                do {
                    _ = try capture.retainOriginalAudio()
                    preconditionFailure("retaining after preparation must fail instead of returning empty audio")
                } catch DictateAudioAccumulator.SealedCapture.ConsumptionError.alreadyFinalized {}
            }
        }
    }

    private static func preparedAudioDetectsTrailingSpeechAfterRelease() throws {
        let rate = 16_000.0
        let total = Int(rate * 1.2)
        let releaseSample = Int(rate * 1.0)

        func makeSamples(tail: (Int) -> Float) -> [Float] {
            (0..<total).map { i in
                if i >= Int(rate * 0.1), i < Int(rate * 0.8) {
                    return Float(sin(Double(i) / rate * 2 * .pi * 220)) * 0.25
                }
                if i >= releaseSample {
                    return tail(i - releaseSample)
                }
                return 0
            }
        }

        // Trailing silence after release must allow speculative transcript use.
        let silentTail = try DictateAudioProcessor.prepare(
            DictateRawAudio(samples: makeSamples { _ in 0 }, sampleRate: rate)
        )
        precondition(!silentTail.hasSpeech(from: releaseSample), "Trailing silence must not count as speech")

        // A short 15 ms key-release click must not discard the speculative transcript.
        let clickLength = Int(rate * 0.015)
        let clickTail = try DictateAudioProcessor.prepare(
            DictateRawAudio(
                samples: makeSamples { offset in
                    offset < clickLength ? Float(sin(Double(offset) / rate * 2 * .pi * 800)) * 0.3 : 0
                },
                sampleRate: rate
            )
        )
        precondition(!clickTail.hasSpeech(from: releaseSample), "Short key-release click must not count as speech")

        // Sustained 80 ms speech after release must trigger a full re-transcription.
        let speechLength = Int(rate * 0.080)
        let speechTail = try DictateAudioProcessor.prepare(
            DictateRawAudio(
                samples: makeSamples { offset in
                    offset < speechLength ? Float(sin(Double(offset) / rate * 2 * .pi * 240)) * 0.25 : 0
                },
                sampleRate: rate
            )
        )
        precondition(speechTail.hasSpeech(from: releaseSample), "Sustained speech after release must be detected")
    }

    private static func accumulatorDownmixesAndCapsCapture() {
        let sampleRate = 16_000.0
        let maximumFrames = 80
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: Double(maximumFrames) / sampleRate
        )
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: 128
        ), let channels = buffer.floatChannelData else {
            preconditionFailure("Could not create a stereo test buffer")
        }

        buffer.frameLength = 128
        for frame in 0..<128 {
            channels[0][frame] = 0.75
            channels[1][frame] = -0.25
        }

        precondition(!accumulator.limitReached)
        buffer.frameLength = 40
        precondition(!accumulator.append(from: buffer), "the cap is not full yet")
        buffer.frameLength = 128
        precondition(accumulator.append(from: buffer), "the cap should signal once")
        precondition(
            !accumulator.append(from: buffer),
            "the duration-cap signal must not repeat"
        )
        precondition(accumulator.limitReached, "the cap should remain observable")

        let sealedCapture = accumulator.seal()
        precondition(sealedCapture.sampleCount == maximumFrames)
        precondition(!sealedCapture.isEmpty)
        precondition(sealedCapture.limitReached)
        precondition(sealedCapture.captureIsComplete)
        precondition(!sealedCapture.hasCaptureError)
        let raw = finishOffMainThread(sealedCapture)
        precondition(raw.samples.count == maximumFrames, "capture must be bounded")
        precondition(
            abs(raw.duration - Double(maximumFrames) / sampleRate) < 0.000_001,
            "raw duration should describe retained samples"
        )
        precondition(
            raw.samples.allSatisfy { abs($0 - 0.25) < 0.000_001 },
            "stereo channels should be averaged to mono"
        )
        precondition(
            accumulator.finish().samples == raw.samples,
            "finish should be idempotent"
        )
        do {
            _ = try sealedCapture.consume()
            preconditionFailure("consume should not take finish's cached snapshot")
        } catch DictateAudioAccumulator.SealedCapture.ConsumptionError.alreadyFinalized {
            // Expected.
        } catch {
            preconditionFailure("Unexpected post-finish consume error: \(error)")
        }

        let clamped = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: 30 * 60
        )
        precondition(
            clamped.maximumDuration == 10 * 60,
            "callers must not raise the ten-minute capture cap"
        )
    }

    private static func sealSnapshotsLimitReachedAfterWaitingForAppend() {
        let sampleRate = 16_000.0
        let frameCount = 64
        let appendReserved = DispatchSemaphore(value: 0)
        let allowAppendToFinish = DispatchSemaphore(value: 0)
        let sealIsWaiting = DispatchSemaphore(value: 0)
        let appendFinished = DispatchSemaphore(value: 0)
        let sealFinished = DispatchSemaphore(value: 0)
        let appendResult = LockedValue<Bool>()
        let sealResult = LockedValue<DictateAudioAccumulator.SealedCapture>()
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: Double(frameCount) / sampleRate,
            testingHooks: .init(
                appendDidReserve: {
                    appendReserved.signal()
                    precondition(
                        allowAppendToFinish.wait(
                            timeout: .now() + .seconds(5)
                        ) == .success,
                        "timed out releasing the blocked append"
                    )
                },
                sealWillWaitForActiveAppends: {
                    sealIsWaiting.signal()
                }
            )
        )
        let buffer = makeMonoBuffer(
            frameCount: frameCount,
            sampleRate: sampleRate,
            value: 0.25
        )

        DispatchQueue.global(qos: .userInitiated).async {
            appendResult.store(accumulator.append(from: buffer))
            appendFinished.signal()
        }
        wait(appendReserved, message: "append did not reach its barrier")

        DispatchQueue.global(qos: .userInitiated).async {
            sealResult.store(accumulator.seal())
            sealFinished.signal()
        }
        wait(sealIsWaiting, message: "seal did not wait for the active append")
        allowAppendToFinish.signal()
        wait(appendFinished, message: "append did not finish")
        wait(sealFinished, message: "seal did not finish")

        precondition(appendResult.load() == true, "the cap signal should fire once")
        guard let capture = sealResult.load() else {
            preconditionFailure("concurrent seal returned no capture")
        }
        precondition(capture.sampleCount == frameCount)
        precondition(
            capture.limitReached,
            "seal must snapshot the cap after its active append completes"
        )
        precondition(capture.captureIsComplete)
        precondition(!capture.hasCaptureError)
        precondition(finishOffMainThread(capture).samples.count == frameCount)
    }

    private static func sealWaitsForAcceptedBufferDeliveryAndStopsLaterDelivery() {
        let hookStarted = DispatchSemaphore(value: 0)
        let finishHook = DispatchSemaphore(value: 0)
        let sealWaiting = DispatchSemaphore(value: 0)
        let appendFinished = DispatchSemaphore(value: 0)
        let sealFinished = DispatchSemaphore(value: 0)
        let delivered = LockedValue<Bool>()
        let captured = LockedValue<DictateAudioAccumulator.SealedCapture>()
        let accumulator = DictateAudioAccumulator(sampleRate: 16_000,
            testingHooks: .init(sealWillWaitForActiveAppends: { sealWaiting.signal() }))
        let buffer = makeMonoBuffer(frameCount: 64, sampleRate: 16_000, value: 0.25)
        DispatchQueue.global(qos: .userInitiated).async {
            accumulator.append(from: buffer, onAcceptedBuffer: {
                hookStarted.signal()
                wait(finishHook, message: "accepted buffer delivery was not released")
                delivered.store(true)
            })
            appendFinished.signal()
        }
        wait(hookStarted, message: "accepted buffer delivery did not start")
        DispatchQueue.global(qos: .userInitiated).async {
            captured.store(accumulator.seal())
            sealFinished.signal()
        }
        wait(sealWaiting, message: "seal must wait for the last streaming buffer")
        precondition(delivered.load() == nil)
        finishHook.signal()
        wait(appendFinished, message: "accepted buffer did not finish")
        wait(sealFinished, message: "seal did not finish")
        precondition(delivered.load() == true)
        guard let capture = captured.load() else { preconditionFailure("Missing sealed capture") }
        precondition(capture.sampleCount == 64 && capture.captureIsComplete)
        accumulator.append(from: buffer, onAcceptedBuffer: {
            preconditionFailure("A buffer after seal must not reach a streaming provider")
        })
        precondition(finishOffMainThread(capture).samples == [Float](repeating: 0.25, count: 64))
    }

    private static func chunkRolloverUsesSpareAndRefillsOffCallback() {
        let sampleRate = 16_000.0
        let chunkFrameCount = Int(sampleRate * 0.75)
        let refillFinished = DispatchSemaphore(value: 0)
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: 10,
            testingHooks: .init(
                refillDidAllocate: {
                    precondition(
                        !Thread.isMainThread,
                        "spare allocation must run on the utility queue"
                    )
                    refillFinished.signal()
                }
            )
        )
        let buffer = makeMonoBuffer(
            frameCount: chunkFrameCount,
            sampleRate: sampleRate,
            value: 0.125
        )

        let initial = accumulator.storageStatistics
        precondition(initial.preallocatedChunkCount == 4)
        precondition(initial.spareChunkCapacity >= 3)
        precondition(initial.spareChunkCount == initial.spareChunkCapacity)
        precondition(initial.realtimeAllocationCount == 0)

        precondition(!accumulator.append(from: buffer))
        precondition(!accumulator.append(from: buffer))
        wait(refillFinished, message: "asynchronous spare refill did not finish")

        let refilled = accumulator.storageStatistics
        precondition(refilled.realtimeAllocationCount == 0)
        precondition(refilled.asynchronousRefillChunkCount == 1)
        precondition(refilled.spareChunkCount == refilled.spareChunkCapacity)
        precondition(
            refilled.maximumObservedSpareChunkCount <= refilled.spareChunkCapacity,
            "asynchronous refill must remain bounded"
        )

        let capture = accumulator.seal()
        precondition(capture.captureIsComplete)
        precondition(!capture.hasCaptureError)
        precondition(!capture.limitReached)
        precondition(
            finishOffMainThread(capture).samples.count == chunkFrameCount * 2
        )
    }

    private static func sparePoolExhaustionFailsClosed() throws {
        let sampleRate = 16_000.0
        let chunkFrameCount = Int(sampleRate * 0.75)
        let refillBarrier = OneShotBlockingHook()
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: 10,
            testingHooks: .init(
                refillWillAllocate: {
                    refillBarrier.blockOnce()
                }
            )
        )
        let buffer = makeMonoBuffer(
            frameCount: chunkFrameCount,
            sampleRate: sampleRate,
            value: 0.20
        )

        precondition(!accumulator.append(from: buffer))
        precondition(!accumulator.append(from: buffer))
        refillBarrier.waitUntilBlocked()
        precondition(!accumulator.append(from: buffer))
        precondition(!accumulator.append(from: buffer))
        precondition(
            accumulator.append(from: buffer),
            "spare exhaustion should emit one terminal signal"
        )
        precondition(
            !accumulator.append(from: buffer),
            "the storage-failure signal must not repeat"
        )
        precondition(!accumulator.limitReached)
        precondition(accumulator.hasCaptureError)

        let exhausted = accumulator.storageStatistics
        precondition(exhausted.realtimeAllocationCount == 0)
        precondition(exhausted.asynchronousRefillChunkCount == 0)
        precondition(exhausted.spareChunkCount == 0)

        let capture = accumulator.seal()
        refillBarrier.unblock()
        precondition(!capture.limitReached)
        precondition(capture.hasCaptureError)
        precondition(
            !capture.captureIsComplete,
            "controller metadata must reject a capture with dropped input"
        )
        precondition(capture.sampleCount == chunkFrameCount * 4)
        let raw = try capture.consume()
        precondition(raw.samples.count == capture.sampleCount)
        precondition(raw.samples.allSatisfy { abs($0 - 0.20) < 0.000_001 })
    }

    private static func sealedCaptureTransfersAudioOnlyOnce() throws {
        let sampleRate = 16_000.0
        let frameCount = 64
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: Double(frameCount) / sampleRate
        )
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ), let channel = buffer.floatChannelData?[0] else {
            preconditionFailure("Could not create a mono consumption test buffer")
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)
        let expected = (0..<frameCount).map { Float($0) / Float(frameCount) }
        for frame in 0..<frameCount {
            channel[frame] = expected[frame]
        }
        precondition(accumulator.append(from: buffer))

        let capture = accumulator.seal()
        let consumed = try capture.consume()
        precondition(consumed.samples == expected, "consume should transfer captured PCM")
        precondition(consumed.sampleRate == sampleRate)
        precondition(consumed.duration == Double(frameCount) / sampleRate)

        do {
            _ = try capture.consume()
            preconditionFailure("consume must transfer ownership only once")
        } catch DictateAudioAccumulator.SealedCapture.ConsumptionError.alreadyFinalized {
            // Expected; no zero-filled replacement recording is produced.
        }
    }

    private static func unsupportedCaptureSampleRatesFailClosedWithoutTrapping() {
        precondition(
            DictateAudioAccumulator.maximumSupportedCaptureSampleRate == 96_000,
            "capture should expose a sane hardware sample-rate ceiling"
        )
        precondition(
            DictateAudioProcessor.maximumSupportedCaptureSampleRate
                == DictateAudioAccumulator.maximumSupportedCaptureSampleRate
        )

        for sampleRate in [96_001.0, Double.infinity, Double.nan] {
            let accumulator = DictateAudioAccumulator(sampleRate: sampleRate)
            precondition(
                accumulator.finish().samples.isEmpty,
                "unsupported runtime formats should fail closed, not trap"
            )
        }

        let unsupportedRaw = DictateRawAudio(
            samples: [Float](repeating: 0, count: 19_201),
            sampleRate: 96_001
        )
        do {
            _ = try DictateAudioProcessor.prepare(unsupportedRaw)
            preconditionFailure("unsupported processing rates should be rejected")
        } catch DictateAudioProcessorError.invalidAudio {
            // Expected.
        } catch {
            preconditionFailure("Unexpected sample-rate error: \(error)")
        }
    }

    private static func acceptsQuietContinuousSpeechWithoutEdgeSilence() throws {
        let sampleRate = 16_000.0
        var samples: [Float] = []
        appendTone(
            duration: 0.50,
            frequency: 220,
            amplitude: 0.014, // Sine RMS is approximately -40 dBFS.
            sampleRate: sampleRate,
            to: &samples
        )

        let prepared = try DictateAudioProcessor.prepare(
            DictateRawAudio(samples: samples, sampleRate: sampleRate)
        )
        precondition(
            prepared.processedDuration > 0.45,
            "quiet speech occupying both edges should pass energy VAD"
        )
    }

    private static func wavHeaderUsesPCM16AndClipsSamples() throws {
        let sampleRate = 16_000.0
        let sampleCount = Int(sampleRate * 0.20)
        let samples = (0..<sampleCount).map { index in
            index.isMultiple(of: 2) ? Float(2) : Float(-2)
        }
        let prepared = try DictateAudioProcessor.prepare(
            DictateRawAudio(samples: samples, sampleRate: sampleRate)
        )
        let data = prepared.data

        precondition(data.count == 44 + sampleCount * 2)
        precondition(Array(data[0..<4]) == Array("RIFF".utf8))
        precondition(Array(data[8..<12]) == Array("WAVE".utf8))
        precondition(Array(data[12..<16]) == Array("fmt ".utf8))
        precondition(Array(data[36..<40]) == Array("data".utf8))
        precondition(littleEndianUInt32(data, at: 4) == UInt32(data.count - 8))
        precondition(littleEndianUInt32(data, at: 16) == 16)
        precondition(littleEndianUInt16(data, at: 20) == 1)
        precondition(littleEndianUInt16(data, at: 22) == 1)
        precondition(littleEndianUInt32(data, at: 24) == 16_000)
        precondition(littleEndianUInt32(data, at: 28) == 32_000)
        precondition(littleEndianUInt16(data, at: 32) == 2)
        precondition(littleEndianUInt16(data, at: 34) == 16)
        precondition(littleEndianUInt32(data, at: 40) == UInt32(sampleCount * 2))
        precondition(littleEndianInt16(data, at: 44) == .max)
        precondition(littleEndianInt16(data, at: 46) == .min)

        let decoded = try decode(data)
        precondition(decoded.sampleRate == sampleRate)
        precondition(decoded.samples.count == sampleCount)
    }

    private static func trimsOnlyEdgeSilenceAndProducesReadableWAV() throws {
        let sourceSampleRate = 48_000.0
        var samples: [Float] = []
        appendSilence(duration: 0.50, sampleRate: sourceSampleRate, to: &samples)
        appendTone(
            duration: 0.34,
            frequency: 220,
            amplitude: 0.16,
            sampleRate: sourceSampleRate,
            to: &samples
        )
        appendSilence(duration: 0.45, sampleRate: sourceSampleRate, to: &samples)
        appendTone(
            duration: 0.34,
            frequency: 330,
            amplitude: 0.14,
            sampleRate: sourceSampleRate,
            to: &samples
        )
        appendSilence(duration: 0.50, sampleRate: sourceSampleRate, to: &samples)

        let raw = DictateRawAudio(samples: samples, sampleRate: sourceSampleRate)
        let prepared = try DictateAudioProcessor.prepare(raw)

        precondition(prepared.format == "wav")
        precondition(prepared.mimeType == "audio/wav")
        precondition(!prepared.data.isEmpty, "WAV data should not be empty")
        precondition(prepared.bytes == prepared.data.count)
        precondition(
            abs(prepared.originalDuration - raw.duration) < 0.000_001,
            "original duration should be retained"
        )
        precondition(
            prepared.processedDuration < raw.duration - 0.45,
            "leading and trailing silence should be trimmed"
        )
        precondition(
            prepared.processedDuration > 1.20,
            "the internal pause must remain in the prepared audio"
        )

        let decoded = try decode(prepared.data)
        precondition(decoded.sampleRate == 16_000, "WAV must be 16 kHz")
        precondition(decoded.channelCount == 1, "WAV must be mono")
        precondition(
            decoded.formatID == kAudioFormatLinearPCM,
            "WAV data must contain linear PCM"
        )
        precondition(!decoded.samples.isEmpty, "WAV should decode to PCM")
        precondition(
            abs(Double(decoded.samples.count) / decoded.sampleRate
                - prepared.processedDuration) < 0.025,
            "encoded duration should match prepared duration"
        )

        precondition(
            rms(decoded.samples, from: 0.20, to: 0.40, sampleRate: decoded.sampleRate) > 0.05,
            "the first speech-like region should remain"
        )
        precondition(
            rms(decoded.samples, from: 0.60, to: 0.80, sampleRate: decoded.sampleRate) < 0.005,
            "silence between speech regions should not be removed"
        )
        precondition(
            rms(decoded.samples, from: 1.00, to: 1.20, sampleRate: decoded.sampleRate) > 0.04,
            "the second speech-like region should remain"
        )
    }

    private static func incrementalMatchesOfflineAcrossAwkwardBoundaries() async throws {
        for sourceSampleRate in [44_100.0, 48_000.0] {
            let sampleCount = Int(sourceSampleRate * 2.137) + 13
            var samples: [Float] = []
            samples.reserveCapacity(sampleCount)
            for frame in 0..<sampleCount {
                let time = Double(frame) / sourceSampleRate
                let fundamental = sin(2 * Double.pi * 197 * time)
                let harmonic = sin(2 * Double.pi * 389 * time)
                samples.append(Float(0.12 * fundamental + 0.035 * harmonic))
            }
            let expectedTargetCount = Int(
                (Double(sampleCount) * 16_000 / sourceSampleRate).rounded()
            )
            precondition(
                !expectedTargetCount.isMultiple(of: 320),
                "the fixture must exercise a partial final 20 ms block"
            )

            let offline = try DictateAudioProcessor.prepare(
                DictateRawAudio(samples: samples, sampleRate: sourceSampleRate)
            )
            let sink = TargetSampleRecorder()
            let accumulator = DictateAudioAccumulator(
                sampleRate: sourceSampleRate,
                maximumDuration: 3,
                preparesIncrementally: true,
                targetSampleSink: { sink.record($0) }
            )
            let appendSizes = [997, 4_093, 511, 8_192, 1_307, 2_003]
            var offset = 0
            var appendIndex = 0
            while offset < samples.count {
                let count = min(
                    appendSizes[appendIndex % appendSizes.count],
                    samples.count - offset
                )
                let buffer = makeMonoBuffer(
                    samples: samples[offset..<(offset + count)],
                    sampleRate: sourceSampleRate
                )
                precondition(!accumulator.append(from: buffer))
                offset += count
                appendIndex += 1
            }

            let capture = accumulator.seal()
            precondition(capture.captureIsComplete)
            precondition(capture.sampleCount == samples.count)
            let incremental = try await capture.prepare()
            precondition(
                incremental.data == offline.data,
                "incremental and offline WAV bytes must match at \(sourceSampleRate) Hz"
            )
            precondition(
                incremental.processedDuration == offline.processedDuration
            )
            precondition(
                incremental.originalDuration == offline.originalDuration
            )
            precondition(
                sink.count == expectedTargetCount,
                "the sample sink must see every 16 kHz sample by the time prepare() returns"
            )
        }
    }

    private static func copiesWrittenSamplesWhileCapturing() {
        let sampleRate = 48_000.0
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: 3,
            preparesIncrementally: true
        )
        let samples = (0..<Int(sampleRate * 2.1)).map { Float($0 % 1_000) / 1_000 }
        var offset = 0
        while offset < samples.count {
            let count = min(997, samples.count - offset)
            precondition(!accumulator.append(from: makeMonoBuffer(
                samples: samples[offset..<(offset + count)],
                sampleRate: sampleRate
            )))
            offset += count
        }
        for start in [0, 1, 35_999, 36_000, 50_123, samples.count - 5] {
            let copy = accumulator.copyWrittenSamples(from: start)
            precondition(copy == Array(samples[start...]), "live copy from \(start) must match")
        }
        precondition(accumulator.copyWrittenSamples(from: samples.count).isEmpty)
        _ = accumulator.seal()
        precondition(accumulator.copyWrittenSamples(from: 0).isEmpty, "no copies after sealing")
    }

    private static func incrementalSilenceIsRejected() async {
        let sampleRate = 48_000.0
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: 2,
            preparesIncrementally: true
        )
        let silence = makeMonoBuffer(
            frameCount: Int(sampleRate),
            sampleRate: sampleRate,
            value: 0
        )
        precondition(!accumulator.append(from: silence))
        let capture = accumulator.seal()
        do {
            _ = try await capture.prepare()
            preconditionFailure("incremental silence should not be encoded")
        } catch DictateAudioProcessorError.noMeaningfulSpeech {
            // Expected.
        } catch {
            preconditionFailure("Unexpected incremental silence error: \(error)")
        }
    }

    private static func cancellationReleasesIncrementalWorkerSafely() async {
        let sampleRate = 16_000.0
        let chunkFrameCount = Int(sampleRate * 0.75)
        let processingBarrier = OneShotBlockingHook()
        let workerTerminated = DispatchSemaphore(value: 0)
        let accumulator = DictateAudioAccumulator(
            sampleRate: sampleRate,
            maximumDuration: 2,
            preparesIncrementally: true,
            testingHooks: .init(
                incrementalPreparationWillProcessChunk: {
                    processingBarrier.blockOnce()
                },
                incrementalPreparationDidTerminate: {
                    workerTerminated.signal()
                }
            )
        )
        let buffer = makeMonoBuffer(
            frameCount: chunkFrameCount,
            sampleRate: sampleRate,
            value: 0.20
        )

        precondition(!accumulator.append(from: buffer))
        processingBarrier.waitUntilBlocked()
        let capture = accumulator.seal()
        let task = Task {
            try await capture.prepare()
        }
        await Task.yield()
        task.cancel()
        do {
            _ = try await task.value
            preconditionFailure("cancelled incremental preparation should throw")
        } catch is CancellationError {
            // The capture may release its raw references while the worker still
            // owns the selected chunk; that ownership must remain safe.
        } catch {
            preconditionFailure("Unexpected cancellation error: \(error)")
        }

        processingBarrier.unblock()
        wait(workerTerminated, message: "cancelled worker did not terminate")
    }

    private static func rejectsSilence() {
        let sampleRate = 16_000.0
        let raw = DictateRawAudio(
            samples: [Float](repeating: 0, count: Int(sampleRate)),
            sampleRate: sampleRate
        )
        do {
            _ = try DictateAudioProcessor.prepare(raw)
            preconditionFailure("silence should not be encoded")
        } catch DictateAudioProcessorError.noMeaningfulSpeech {
            // Expected.
        } catch {
            preconditionFailure("Unexpected silence error: \(error)")
        }
    }

    private static func rejectsNonfiniteSamples() {
        let sampleRate = 16_000.0
        var samples = [Float](repeating: 0.2, count: Int(sampleRate * 0.20))
        samples[samples.count / 2] = .nan
        do {
            _ = try DictateAudioProcessor.prepare(
                DictateRawAudio(samples: samples, sampleRate: sampleRate)
            )
            preconditionFailure("nonfinite samples must not reach the WAV payload")
        } catch DictateAudioProcessorError.invalidAudio {
            // Expected.
        } catch {
            preconditionFailure("Unexpected nonfinite-audio error: \(error)")
        }
    }

    private static func rejectsShortTransient() {
        let sampleRate = 16_000.0
        var samples: [Float] = []
        appendSilence(duration: 0.47, sampleRate: sampleRate, to: &samples)
        appendTone(
            duration: 0.060,
            frequency: 2_000,
            amplitude: 0.9,
            sampleRate: sampleRate,
            to: &samples
        )
        appendSilence(duration: 0.47, sampleRate: sampleRate, to: &samples)

        do {
            _ = try DictateAudioProcessor.prepare(
                DictateRawAudio(samples: samples, sampleRate: sampleRate)
            )
            preconditionFailure("a 60 ms click-like transient is not speech")
        } catch DictateAudioProcessorError.noMeaningfulSpeech {
            // Expected.
        } catch {
            preconditionFailure("Unexpected transient error: \(error)")
        }
    }

    private static func rejectsOverlongMetadataWithoutAllocatingTenMinutes() {
        let raw = DictateRawAudio(
            samples: [0],
            sampleRate: 16_000,
            duration: DictateAudioProcessor.maximumDuration + 1
        )
        do {
            _ = try DictateAudioProcessor.prepare(raw)
            preconditionFailure("overlong recordings should be rejected")
        } catch DictateAudioProcessorError.recordingTooLong {
            // Expected.
        } catch {
            preconditionFailure("Unexpected duration-cap error: \(error)")
        }
    }

    private static func preparesFullTenMinuteRecording() throws {
        let rate = 16_000.0
        let count = Int(rate * 10 * 60)
        let samples = (0..<count).map { frame in
            Float(sin(Double(frame) * 2 * .pi * 173 / rate)) * 0.2
        }
        let prepared = try DictateAudioProcessor.prepare(DictateRawAudio(samples: samples, sampleRate: rate))
        precondition(prepared.originalDuration == 600)
        precondition(prepared.data.count > 16 * 1_024 * 1_024, "the former payload cap must not reject ten minutes")
        precondition(prepared.data.count <= DictateAudioProcessor.maximumPayloadBytes)
    }

    private static func cappedRecordingsKeepRecoveryAudioAfterFailureOrCancellation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("super-dictation-recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        for cancelled in [false, true] {
            let rate = 16_000.0
            let samples = (0..<32_000).map { frame -> Float in
                cancelled ? Float(sin(Double(frame) * 2 * .pi * 173 / rate)) * 0.2 : 0
            }
            let accumulator = DictateAudioAccumulator(sampleRate: rate, maximumDuration: 2, preparesIncrementally: true)
            precondition(accumulator.append(from: makeMonoBuffer(samples: samples[...], sampleRate: rate)))
            let capture = accumulator.seal()
            precondition(capture.limitReached && capture.captureIsComplete)
            let task = Task.detached {
                if cancelled { withUnsafeCurrentTask { $0?.cancel() } }
                let url = try DictateAudioRecovery.save(capture, directory: directory)
                do {
                    _ = try await capture.prepare()
                    preconditionFailure("silence or cancellation must fail transcription preparation")
                } catch is CancellationError {
                    precondition(cancelled)
                } catch DictateAudioProcessorError.noMeaningfulSpeech {
                    precondition(!cancelled)
                }
                return url
            }
            let url = try await task.value
            let file = try AVAudioFile(forReading: url)
            precondition(file.length == samples.count && file.fileFormat.sampleRate == rate)
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
            var offset = 0
            while file.framePosition < file.length {
                try file.read(into: buffer)
                precondition(buffer.frameLength > 0)
                for frame in 0..<Int(buffer.frameLength) {
                    precondition(
                        buffer.floatChannelData![0][frame].bitPattern == samples[offset + frame].bitPattern,
                        "backup sample mismatch; cancelled=\(cancelled); frame=\(offset + frame); actual=\(buffer.floatChannelData![0][frame]); expected=\(samples[offset + frame])"
                    )
                }
                offset += Int(buffer.frameLength)
            }
            precondition(offset == samples.count)
            precondition(!FileManager.default.fileExists(atPath: url.deletingPathExtension().path + "-pending.wav"))
        }
        let saved = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        precondition(saved.count == 2)
    }

    private static func appendSilence(
        duration: TimeInterval,
        sampleRate: Double,
        to samples: inout [Float]
    ) {
        samples.append(
            contentsOf: repeatElement(0, count: Int(duration * sampleRate))
        )
    }

    private static func appendTone(
        duration: TimeInterval,
        frequency: Double,
        amplitude: Float,
        sampleRate: Double,
        to samples: inout [Float]
    ) {
        let count = Int(duration * sampleRate)
        for frame in 0..<count {
            let phase = 2 * Double.pi * frequency * Double(frame) / sampleRate
            samples.append(amplitude * Float(sin(phase)))
        }
    }

    private static func makeMonoBuffer(
        frameCount: Int,
        sampleRate: Double,
        value: Float
    ) -> AVAudioPCMBuffer {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        ), let channel = buffer.floatChannelData?[0] else {
            preconditionFailure("Could not create a mono test buffer")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        for frame in 0..<frameCount {
            channel[frame] = value
        }
        return buffer
    }

    private static func makeMonoBuffer(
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
            preconditionFailure("Could not create a sliced mono test buffer")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (destination, sample) in samples.enumerated() {
            channel[destination] = sample
        }
        return buffer
    }

    private static func wait(
        _ semaphore: DispatchSemaphore,
        message: String
    ) {
        precondition(
            semaphore.wait(timeout: .now() + .seconds(5)) == .success,
            message
        )
    }

    private final class OneShotBlockingHook: @unchecked Sendable {
        private let lock = NSLock()
        private let entered = DispatchSemaphore(value: 0)
        private let release = DispatchSemaphore(value: 0)
        private var hasBlocked = false

        func blockOnce() {
            lock.lock()
            let shouldBlock = !hasBlocked
            hasBlocked = true
            lock.unlock()
            guard shouldBlock else { return }

            entered.signal()
            precondition(
                release.wait(timeout: .now() + .seconds(5)) == .success,
                "timed out releasing the refill barrier"
            )
        }

        func waitUntilBlocked() {
            wait(entered, message: "refill did not reach its allocation barrier")
        }

        func unblock() {
            release.signal()
        }
    }

    private final class LockedValue<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value?

        func store(_ value: Value) {
            lock.lock()
            storage = value
            lock.unlock()
        }

        func load() -> Value? {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private static func finishOffMainThread(
        _ capture: DictateAudioAccumulator.SealedCapture
    ) -> DictateRawAudio {
        let result = LockedValue<DictateRawAudio>()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            precondition(!Thread.isMainThread, "flattening must stay off the main thread")
            result.store(capture.finish())
            finished.signal()
        }
        precondition(
            finished.wait(timeout: .now() + .seconds(5)) == .success,
            "background flattening timed out"
        )
        guard let audio = result.load() else {
            preconditionFailure("background flattening returned no audio")
        }
        return audio
    }

    private struct DecodedAudio {
        let samples: [Float]
        let sampleRate: Double
        let channelCount: AVAudioChannelCount
        let formatID: AudioFormatID
    }

    private static func decode(_ data: Data) throws -> DecodedAudio {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "super-dictate-audio-test-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("prepared.wav")
        try data.write(to: url, options: .atomic)
        let file = try AVAudioFile(forReading: url)
        let frameCapacity = AVAudioFrameCount(file.length)
        guard frameCapacity > 0,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: file.processingFormat,
                  frameCapacity: frameCapacity
              ) else {
            preconditionFailure("Could not create a WAV decode buffer")
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0] else {
            preconditionFailure("Decoded WAV is not Float32 PCM")
        }

        return DecodedAudio(
            samples: Array(
                UnsafeBufferPointer(
                    start: channel,
                    count: Int(buffer.frameLength)
                )
            ),
            sampleRate: file.processingFormat.sampleRate,
            channelCount: file.fileFormat.channelCount,
            formatID: file.fileFormat.streamDescription.pointee.mFormatID
        )
    }

    private static func littleEndianUInt16(_ data: Data, at offset: Int) -> UInt16 {
        precondition(offset >= 0 && offset + 2 <= data.count)
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func littleEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        precondition(offset >= 0 && offset + 4 <= data.count)
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func littleEndianInt16(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: littleEndianUInt16(data, at: offset))
    }

    private static func rms(
        _ samples: [Float],
        from startTime: TimeInterval,
        to endTime: TimeInterval,
        sampleRate: Double
    ) -> Double {
        let start = min(samples.count, max(0, Int(startTime * sampleRate)))
        let end = min(samples.count, max(start, Int(endTime * sampleRate)))
        precondition(end > start, "RMS test window must contain audio")
        var sum = 0.0
        for sample in samples[start..<end] {
            sum += Double(sample * sample)
        }
        return sqrt(sum / Double(end - start))
    }
}

private final class TargetSampleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storedCount = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedCount
    }

    func record(_ samples: UnsafeBufferPointer<Float>) {
        lock.lock()
        storedCount += samples.count
        lock.unlock()
    }
}
