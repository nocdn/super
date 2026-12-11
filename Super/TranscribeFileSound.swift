@preconcurrency import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// The sound of an audio or video file, as Dictate takes recordings: 16 kHz
/// mono. A video's picture is never decoded.
nonisolated enum TranscribeFileSound {
    /// Longest file accepted (decoded, two hours is about 460 MB).
    private static let maximumDuration: TimeInterval = 2 * 60 * 60

    enum Failure: LocalizedError {
        case tooLong
        case noSound
        case needsFFmpeg(String)

        /// For the pill.
        var summary: String {
            switch self {
            case .tooLong: "Longer than two hours"
            case .noSound: "No sound found"
            case .needsFFmpeg(let format): "\(format) needs FFmpeg"
            }
        }

        var errorDescription: String? {
            switch self {
            case .tooLong: "Files longer than two hours can't be transcribed."
            case .noSound: "The file has no sound."
            case .needsFFmpeg(let format): "macOS can't open \(format) files; FFmpeg can, but isn't installed."
            }
        }
    }

    /// macOS reads what it can; FFmpeg, if installed, the rest (MKV, WebM,
    /// AVI, WMV and the like).
    static func samples(of url: URL, ffmpegURL: URL? = installedFFmpegURL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        if let video = try? await asset.loadTracks(withMediaType: .video), !video.isEmpty {
            return try await soundtrack(of: asset)
        }
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            guard let ffmpegURL else {
                let type = UTType(filenameExtension: url.pathExtension)
                throw type?.conforms(to: .audio) == true ? error : Failure.needsFFmpeg(url.pathExtension.uppercased())
            }
            return try await soundtrack(of: url, readBy: ffmpegURL)
        }
        return try samples(of: file)
    }

    /// All of a video's sound tracks that play, mixed: screen recordings keep
    /// the microphone and the Mac's sound apart. (Other languages don't play
    /// unless chosen.)
    private static func soundtrack(of asset: AVURLAsset) async throws -> [Float] {
        let duration = try await asset.load(.duration).seconds
        guard duration <= maximumDuration else { throw Failure.tooLong }
        var tracks: [AVAssetTrack] = []
        for track in try await asset.loadTracks(withMediaType: .audio) where try await track.load(.isEnabled) {
            tracks.append(track)
        }
        guard !tracks.isEmpty else { throw Failure.noSound }

        // At the file's own rate: asked for another, the reader drops and
        // repeats the odd sample, differently each time.
        let description = try await tracks[0].load(.formatDescriptions).first
        let rate = description?.audioStreamBasicDescription?.mSampleRate ?? 48_000
        guard let source = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false
        ) else { throw DictateAudioProcessorError.invalidAudio }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: source.settings)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? DictateAudioProcessorError.invalidAudio }
        defer { reader.cancelReading() }
        let samples = try resample(from: source, duration: duration) {
            while let buffer = output.copyNextSampleBuffer() {
                let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(buffer))
                guard frames > 0, let sound = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames) else { continue }
                sound.frameLength = frames
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    buffer, at: 0, frameCount: Int32(frames), into: sound.mutableAudioBufferList
                )
                if status == noErr { return sound }
            }
            return nil
        }
        if reader.status == .failed { throw reader.error ?? DictateAudioProcessorError.invalidAudio }
        return samples
    }

    // MARK: FFmpeg

    static var installedFFmpegURL: URL? {
        ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/opt/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile)
            .map(URL.init(fileURLWithPath:))
    }

    private static func soundtrack(of url: URL, readBy ffmpegURL: URL) async throws -> [Float] {
        let process = Process()
        let output = Pipe()
        process.executableURL = ffmpegURL
        process.arguments = [
            "-nostdin", "-hide_banner", "-loglevel", "quiet",
            "-i", url.path,
            "-vn", "-sn", "-dn",
            // Just past the limit, to tell that it's over.
            "-t", "\(Int(maximumDuration) + 1)",
            "-ac", "1", "-ar", "\(Int(DictateAudioProcessor.targetSampleRate))",
            "-f", "f32le", "pipe:1",
        ]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        var data = Data()
        while case let chunk = output.fileHandleForReading.availableData, !chunk.isEmpty {
            guard !Task.isCancelled else {
                process.terminate()
                throw CancellationError()
            }
            data.append(chunk)
        }
        process.waitUntilExit()
        // A damaged end still leaves the sound before it.
        guard !data.isEmpty else { throw Failure.noSound }
        let samples = data.withUnsafeBytes { bytes in
            (0..<bytes.count / MemoryLayout<Float>.stride).map {
                bytes.loadUnaligned(fromByteOffset: $0 * MemoryLayout<Float>.stride, as: Float.self)
            }
        }
        guard Double(samples.count) / DictateAudioProcessor.targetSampleRate <= maximumDuration else {
            throw Failure.tooLong
        }
        return samples
    }

    // MARK: Audio files

    private static func samples(of file: AVAudioFile) throws -> [Float] {
        let source = file.processingFormat
        let duration = Double(file.length) / source.sampleRate
        guard duration <= maximumDuration else { throw Failure.tooLong }
        let chunkFrames: AVAudioFrameCount = 32_768
        guard let chunk = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunkFrames) else {
            throw DictateAudioProcessorError.conversionFailed("Could not allocate buffers.")
        }
        return try resample(from: source, duration: duration) {
            do {
                try file.read(into: chunk, frameCount: chunkFrames)
            } catch {
                return nil
            }
            return chunk.frameLength == 0 ? nil : chunk
        }
    }

    /// Everything `next` gives until it gives nothing, as 16 kHz mono. It may
    /// hand back the same buffer each time.
    private static func resample(
        from source: AVAudioFormat,
        duration: TimeInterval,
        next: @escaping () -> AVAudioPCMBuffer?
    ) throws -> [Float] {
        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: DictateAudioProcessor.targetSampleRate,
            channels: 1,
            interleaved: false
        ),
            let converter = AVAudioConverter(from: source, to: target),
            let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 32_768) else {
            throw DictateAudioProcessorError.conversionFailed("No converter for \(source).")
        }

        var samples: [Float] = []
        samples.reserveCapacity(Int(max(0, duration) * target.sampleRate) + 1)
        var reachedEnd = false
        while true {
            try Task.checkCancellation()
            output.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                guard !reachedEnd, let input = next() else {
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
