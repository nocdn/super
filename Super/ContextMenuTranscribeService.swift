@preconcurrency import AVFoundation
import AppKit
import Foundation
import SharedUI

/// Receives Transcribe requests from the Finder Sync extension: each audio
/// file is transcribed with Dictate's current provider and model (no
/// cleanup), the transcripts are copied, and a "Transcribing 1/2" pill
/// follows the cursor meanwhile.
@MainActor
final class ContextMenuTranscribeService {
    static let shared = ContextMenuTranscribeService()

    private static let title = "Transcribing"
    private static let copiedTitle = "Copied"
    private static let failedTitle = "Failed"

    private var observer: NSObjectProtocol?
    private var pendingBatches: [[URL]] = []
    private var isProcessing = false
    private let pill = CursorProgressPillPresenter()

    private init() {}

    func start() {
        guard observer == nil else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(ContextMenuPreferences.transcribeRequestNotification),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handlePendingRequest() }
        }
        // A request may have been queued while Super was not running.
        handlePendingRequest()
    }

    private func handlePendingRequest() {
        let paths = ContextMenuPreferences.consumeTranscribeRequestPaths()
        guard !paths.isEmpty else { return }
        SuperLog.info("Transcribe request for \(paths.count) file(s)")
        pendingBatches.append(paths.map { URL(fileURLWithPath: $0) })
        guard !isProcessing else { return }
        isProcessing = true
        Task { await processBatches() }
    }

    private func processBatches() async {
        while !pendingBatches.isEmpty {
            await process(pendingBatches.removeFirst())
        }
        isProcessing = false
    }

    private func process(_ urls: [URL]) async {
        let configuration = DictatePreferences.shared.configuration()
        pill.show(
            title: Self.title,
            count: 1,
            total: urls.count,
            showsCountForSingleItem: false,
            reservingTitles: [Self.copiedTitle, Self.failedTitle]
        )

        var transcripts: [String] = []
        for (index, url) in urls.enumerated() {
            pill.update(count: index + 1)
            let startedAt = CACurrentMediaTime()
            do {
                let transcript = try await Task.detached(priority: .userInitiated) {
                    try await Self.transcribe(url, configuration: configuration)
                }.value
                transcripts.append(transcript)
                SuperLog.info(
                    "Transcribe finished; provider=\(configuration.provider.rawValue); characters=\(transcript.count); milliseconds=\(Int((CACurrentMediaTime() - startedAt) * 1000))"
                )
            } catch {
                SuperLog.error("Transcribe failed for \(url.lastPathComponent)", error: error)
            }
        }

        guard !transcripts.isEmpty else {
            NSSound.beep()
            await pill.finish(title: Self.failedTitle, holdFor: .milliseconds(900))
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(transcripts.joined(separator: "\n\n"), forType: .string)
        if transcripts.count < urls.count { NSSound.beep() }
        await pill.finish(title: Self.copiedTitle, holdFor: .milliseconds(700))
    }

    /// Longest file accepted (decoded, two hours is about 460 MB).
    private nonisolated static let maximumFileDuration: TimeInterval = 2 * 60 * 60
    /// Every provider takes this much per request (AssemblyAI caps at 120 s).
    private nonisolated static let maximumSegmentDuration: TimeInterval = 110
    /// A segment ends at the quietest moment in its last stretch this long.
    private nonisolated static let segmentCutWindow: TimeInterval = 20

    /// The file as Dictate would send recordings: 16 kHz mono with the
    /// silence trimmed, as WAV, to the current provider and model. Longer
    /// files go as consecutive segments, cut in pauses, joined back up.
    private nonisolated static func transcribe(
        _ url: URL,
        configuration: DictateProviderConfiguration
    ) async throws -> String {
        let samples = try decode(url)
        var transcripts: [String] = []
        for range in segmentRanges(of: samples) {
            try Task.checkCancellation()
            let prepared: DictatePreparedAudio
            do {
                prepared = try DictateAudioProcessor.prepare(DictateRawAudio(
                    samples: Array(samples[range]),
                    sampleRate: DictateAudioProcessor.targetSampleRate
                ))
            } catch DictateAudioProcessorError.noMeaningfulSpeech,
                    DictateAudioProcessorError.recordingTooShort {
                continue
            }
            let transcript: String
            do {
                transcript = try await DictateTranscriptionClient.transcribe(
                    audioData: prepared.data,
                    format: prepared.format,
                    mimeType: prepared.mimeType,
                    configuration: configuration
                )
            } catch DictateTranscriptionError.emptyTranscript(_) {
                continue
            }
            transcripts.append(transcript)
        }
        guard !transcripts.isEmpty else {
            throw DictateAudioProcessorError.noMeaningfulSpeech
        }
        return transcripts.joined(separator: " ")
    }

    /// Consecutive ranges no longer than `maximumSegmentDuration`, each
    /// (but the last) ending at the quietest 20 ms in its final stretch.
    private nonisolated static func segmentRanges(of samples: [Float]) -> [Range<Int>] {
        let rate = DictateAudioProcessor.targetSampleRate
        let maximum = Int(maximumSegmentDuration * rate)
        let window = Int(segmentCutWindow * rate)
        let frame = Int(0.02 * rate)
        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > maximum {
            var cut = start + maximum
            var quietest = Float.infinity
            var frameStart = start + maximum - window
            while frameStart + frame <= start + maximum {
                var energy: Float = 0
                for sample in samples[frameStart..<(frameStart + frame)] {
                    energy += sample * sample
                }
                if energy < quietest {
                    quietest = energy
                    cut = frameStart + frame / 2
                }
                frameStart += frame
            }
            ranges.append(start..<cut)
            start = cut
        }
        ranges.append(start..<samples.count)
        return ranges
    }

    private nonisolated static func decode(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        guard Double(file.length) / source.sampleRate <= maximumFileDuration else {
            throw ContextMenuTranscribeError.fileTooLong
        }
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: DictateAudioProcessor.targetSampleRate,
            channels: 1,
            interleaved: false
        ),
            let converter = AVAudioConverter(from: source, to: target) else {
            throw DictateAudioProcessorError.conversionFailed("No converter for \(source).")
        }

        let chunkFrames: AVAudioFrameCount = 32_768
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunkFrames),
              let output = AVAudioPCMBuffer(
                pcmFormat: target,
                frameCapacity: AVAudioFrameCount(
                    (Double(chunkFrames) * target.sampleRate / source.sampleRate).rounded(.up)
                ) + 1_024
              ) else {
            throw DictateAudioProcessorError.conversionFailed("Could not allocate buffers.")
        }

        var samples: [Float] = []
        samples.reserveCapacity(Int(Double(file.length) * target.sampleRate / source.sampleRate) + 1)
        var reachedEnd = false
        while true {
            output.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                if reachedEnd {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: chunkFrames)
                } catch {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                if input.frameLength == 0 {
                    reachedEnd = true
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                inputStatus.pointee = .haveData
                return input
            }
            if status == .error {
                throw DictateAudioProcessorError.conversionFailed(
                    conversionError?.localizedDescription ?? "Conversion failed."
                )
            }
            if let channel = output.floatChannelData?[0], output.frameLength > 0 {
                samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            }
            if status == .endOfStream { break }
            if status == .inputRanDry, reachedEnd { break }
        }
        return samples
    }
}

private nonisolated enum ContextMenuTranscribeError: LocalizedError {
    case fileTooLong

    var errorDescription: String? {
        switch self {
        case .fileTooLong: "Files longer than two hours can't be transcribed."
        }
    }
}
