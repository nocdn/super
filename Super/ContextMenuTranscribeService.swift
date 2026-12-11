import AppKit
import Foundation
import SharedUI

/// Receives Transcribe requests from the Finder Sync extension: the sound of
/// each audio or video file is transcribed with Dictate's current provider and model (no
/// cleanup) and the transcripts are copied. Meanwhile the pill near the
/// bottom of the screen says "Transcribing file", or "Transcribing files
/// 1 / 3"; hovering it shows a circle that cancels.
@MainActor
final class ContextMenuTranscribeService {
    static let shared = ContextMenuTranscribeService()

    private var observer: NSObjectProtocol?
    private var pendingBatches: [[URL]] = []
    private var processingTask: Task<Void, Never>?
    /// Dictation's pill takes the same place, so this one steps aside for it.
    private let pill = BottomPillMessagePresenter(stepsAside: true)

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
        guard processingTask == nil else { return }
        processingTask = Task { await processBatches() }
    }

    private func processBatches() async {
        while !Task.isCancelled, !pendingBatches.isEmpty {
            await process(pendingBatches.removeFirst())
        }
        // Cancelled, another run may already have taken over.
        if !Task.isCancelled { processingTask = nil }
    }

    /// Drops every file still to do, and the transcripts already made, as
    /// cancelling a dictation does. The clipboard is left as it was.
    private func cancel() {
        SuperLog.info("Transcribe cancelled; reason=pill cancel button")
        pendingBatches.removeAll()
        processingTask?.cancel()
        processingTask = nil
        pill.fadeOut()
    }

    private func process(_ urls: [URL]) async {
        let configuration = DictatePreferences.shared.configuration()
        var transcripts: [String] = []
        var failure = "Transcription failed"
        for (index, url) in urls.enumerated() {
            pill.showProgress(.working("Transcribing", onFile: index, of: urls.count)) { [weak self] in self?.cancel() }
            let startedAt = CACurrentMediaTime()
            let transcription = Task.detached(priority: .userInitiated) {
                try await Self.transcribe(url, configuration: configuration)
            }
            do {
                let transcript = try await withTaskCancellationHandler {
                    try await transcription.value
                } onCancel: {
                    transcription.cancel()
                }
                transcripts.append(transcript)
                SuperLog.info(
                    "Transcribe finished; provider=\(configuration.provider.rawValue); characters=\(transcript.count); milliseconds=\(Int((CACurrentMediaTime() - startedAt) * 1000))"
                )
            } catch {
                if !Task.isCancelled {
                    if let error = error as? TranscribeFileSound.Failure { failure = error.summary }
                    SuperLog.error("Transcribe failed for \(url.lastPathComponent)", error: error)
                }
            }
            guard !Task.isCancelled else { return }
        }

        guard !transcripts.isEmpty else {
            NSSound.beep()
            await showResult(.label(
                text: failure,
                symbol: .init(name: "xmark", color: .systemRed),
                textColor: .systemRed
            ), holdFor: 1.2)
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(transcripts.joined(separator: "\n\n"), forType: .string)
        if transcripts.count < urls.count { NSSound.beep() }
        await showResult(.label(text: "Copied"), holdFor: BottomPill.messageHoldDuration)
    }

    /// Leaves the result up long enough to read before any next batch.
    private func showResult(_ content: BottomPillMessageView.Content, holdFor hold: TimeInterval) async {
        pill.show(content, holdFor: .seconds(hold))
        try? await Task.sleep(for: .seconds(BottomPill.contentMorphDuration + hold))
    }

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
        let samples = try await TranscribeFileSound.samples(of: url)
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
}
