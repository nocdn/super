//
//  RecordingAudioMixdown.swift
//  snap
//
//  A recording made with Both holds the Mac's sound and the microphone on
//  tracks of their own while it records. Once it stops they're mixed into
//  one track, which every player plays (many play only the first track);
//  the video is copied across as it is.
//

import AVFoundation

nonisolated enum RecordingAudioMixdown {
    enum MixdownError: Error {
        case cannotRead
        case cannotWrite(String)
    }

    /// Mixes the recording's audio tracks into one, in place. Nothing
    /// happens with fewer than two.
    static func mixAudioTracks(of url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard audioTracks.count > 1 else { return }
        let videoTracks = try await asset.loadTracks(withMediaType: .video)

        let output = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)-mixed")
            .appendingPathExtension(url.pathExtension)
        do {
            try await write(asset: asset, videoTracks: videoTracks, audioTracks: audioTracks, to: output)
            _ = try FileManager.default.replaceItemAt(url, withItemAt: output)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    private static func write(
        asset: AVAsset,
        videoTracks: [AVAssetTrack],
        audioTracks: [AVAssetTrack],
        to output: URL
    ) async throws {
        let reader = try AVAssetReader(asset: asset)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []

        for track in videoTracks {
            let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let formats = try await track.load(.formatDescriptions)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formats.first)
            input.transform = try await track.load(.preferredTransform)
            pairs.append((readerOutput, input))
        }

        let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ])
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ])
        pairs.append((mixOutput, audioInput))

        for (readerOutput, input) in pairs {
            readerOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(readerOutput) else { throw MixdownError.cannotRead }
            reader.add(readerOutput)
            guard writer.canAdd(input) else { throw MixdownError.cannotWrite("Cannot add \(input.mediaType.rawValue) input") }
            writer.add(input)
        }

        guard reader.startReading() else { throw reader.error ?? MixdownError.cannotRead }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? MixdownError.cannotWrite("startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        await withTaskGroup(of: Void.self) { group in
            for (index, (readerOutput, input)) in pairs.enumerated() {
                group.addTask {
                    await copySamples(
                        from: readerOutput,
                        to: input,
                        queue: DispatchQueue(label: "snap.recording-mixdown.\(index)")
                    )
                }
            }
        }

        guard reader.status == .completed else {
            writer.cancelWriting()
            throw reader.error ?? MixdownError.cannotRead
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? MixdownError.cannotWrite("finishWriting failed")
        }
    }

    /// Feeds one track across as the writer asks for it, then marks it done.
    private static func copySamples(
        from readerOutput: AVAssetReaderOutput,
        to input: AVAssetWriterInput,
        queue: DispatchQueue
    ) async {
        let box = SampleCopy(readerOutput: readerOutput, input: input)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) {
                guard box.copyWhileReady() else { return }
                continuation.resume()
            }
        }
    }

    private final class SampleCopy: @unchecked Sendable {
        let readerOutput: AVAssetReaderOutput
        let input: AVAssetWriterInput
        private var finished = false

        init(readerOutput: AVAssetReaderOutput, input: AVAssetWriterInput) {
            self.readerOutput = readerOutput
            self.input = input
        }

        /// Appends until the writer wants a pause; true once the track has
        /// run out (only the first time).
        func copyWhileReady() -> Bool {
            guard !finished else { return false }
            while input.isReadyForMoreMediaData {
                guard let sample = readerOutput.copyNextSampleBuffer(), input.append(sample) else {
                    input.markAsFinished()
                    finished = true
                    return true
                }
            }
            return false
        }
    }
}
