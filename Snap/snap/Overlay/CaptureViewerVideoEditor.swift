//
//  CaptureViewerVideoEditor.swift
//  snap
//
//  Playback and editing for a video in the viewer. Playing previews the
//  edit: each kept segment in turn, from the playhead if it is in one,
//  jumping over what was trimmed or deleted and stopping at the end, at
//  the speeds the keyframes and the whole video set (followed live; audio
//  keeps its pitch) and volumes. Saving joins the kept segments, without
//  re-encoding unless speeds, volumes or markup changed (markup is drawn
//  into the frames, see CaptureViewerMarkupOverlay), puts the result in
//  place of the original (see MediaFileStore.publishEditedRecording) and
//  reloads.
//

import AVFoundation
import AppKit

@MainActor
final class CaptureViewerVideoEditor {
    let player: AVPlayer
    private(set) var url: URL
    private(set) var edit = CaptureViewerVideoEdit(duration: 0)

    /// A file finished loading (on open, and after a save), with a fresh edit.
    var onLoad: ((URL, CaptureViewerVideoEdit) -> Void)?
    var onTimeChange: ((Double) -> Void)?
    var onPlayingChange: ((Bool) -> Void)?
    var onThumbnails: (([CGImage]) -> Void)?
    /// Loudness across the whole video, 0 to 1 per step, for the sound lane.
    var onWaveform: (([Float]) -> Void)?

    /// Sound is played (and saved) through a mix that follows the edit's volumes.
    private var audioTrack: AVAssetTrack?

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var loadTask: Task<Void, Never>?
    /// Play as soon as the duration is known (the viewer opens playing).
    private var playsWhenLoaded = false
    /// The segment playing; playback stops at its end, then moves on.
    private var playingSegmentID: UUID?
    /// Moving on to the next segment pauses the player for a moment.
    private var isAdvancing = false
    /// Keyframes to put back, at their new times, once a saved file loads.
    private var carriedKeyframeTimes: [Double] = []

    init(player: AVPlayer, url: URL) {
        self.player = player
        self.url = url
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 60),
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                self?.followSpeed(at: Self.seconds(time))
                self?.onTimeChange?(Self.seconds(time))
            }
        }
        player.currentItem?.audioTimePitchAlgorithm = .spectral
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.playingStatusDidChange() }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let item = notification.object as AnyObject?
            MainActor.assumeIsolated {
                guard let self, item === self.player.currentItem else { return }
                self.segmentDidEnd()
            }
        }
        load(url)
    }

    var isPlaying: Bool { player.timeControlStatus != .paused || isAdvancing }

    var currentTime: Double { Self.seconds(player.currentTime()) }

    /// The file was renamed or saved elsewhere; later saves start from it.
    /// Playback carries on from the file already open.
    func fileDidMove(to url: URL) {
        self.url = url
    }

    /// Stops observing; the viewer is closing.
    func invalidate() {
        loadTask?.cancel()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil
    }

    // MARK: Playback

    func togglePlay() {
        isPlaying ? pause() : play()
    }

    /// Plays the edit from the playhead, or from the first segment when the
    /// playhead is at the very end.
    func play() {
        guard edit.duration > 0 else {
            playsWhenLoaded = true
            return
        }
        let now = currentTime
        let segments = edit.segments
        if let segment = segments.first(where: { now >= $0.start - 0.01 && now < $0.end - 0.05 }) {
            start(segment, seeking: now < segment.start)
        } else if let next = segments.first(where: { $0.start >= now }) {
            start(next, seeking: true)
        } else if let first = segments.first {
            start(first, seeking: true)
        }
    }

    func pause() {
        playsWhenLoaded = false
        isAdvancing = false
        playingSegmentID = nil
        player.pause()
    }

    /// Shows the exact frame at `time`.
    func seek(to time: Double) {
        // Past the playing segment's end is fine to look at while paused.
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.seek(to: Self.time(time), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Follows a new edit. Playing carries on in whichever segment now
    /// holds the playhead, or stops if it was cut away.
    func setEdit(_ edit: CaptureViewerVideoEdit) {
        let volumeChanged = edit.speedChunks.map { [$0.start, $0.end, $0.volumeStart, $0.volumeEnd] }
            != self.edit.speedChunks.map { [$0.start, $0.end, $0.volumeStart, $0.volumeEnd] }
        self.edit = edit
        if volumeChanged { updateAudioMix() }
        guard isPlaying, !isAdvancing else { return }
        let now = currentTime
        if let segment = edit.segments.first(where: { now >= $0.start - 0.01 && now < $0.end }) {
            playingSegmentID = segment.id
            player.currentItem?.forwardPlaybackEndTime = Self.time(segment.end)
        } else {
            pause()
        }
    }

    private func start(_ segment: CaptureViewerVideoSegment, seeking: Bool) {
        playingSegmentID = segment.id
        guard seeking else {
            player.currentItem?.forwardPlaybackEndTime = Self.time(segment.end)
            player.playImmediately(atRate: rate(at: currentTime))
            return
        }
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.seek(to: Self.time(segment.start), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, finished, self.playingSegmentID == segment.id else { return }
                self.player.currentItem?.forwardPlaybackEndTime = Self.time(segment.end)
                self.player.playImmediately(atRate: self.rate(at: segment.start))
            }
        }
    }

    private func rate(at time: Double) -> Float {
        Float(edit.playbackSpeed(at: time, segment: playingSegmentID))
    }

    /// Keeps the playing rate on the edit's speed as it ramps and changes.
    private func followSpeed(at time: Double) {
        guard playingSegmentID != nil, !isAdvancing, player.rate != 0 else { return }
        let target = rate(at: time)
        if abs(player.rate - target) > 0.005 {
            player.rate = target
        }
    }

    /// The playing segment reached its end: on to the next, if any.
    private func segmentDidEnd() {
        guard let current = playingSegmentID,
              let index = edit.index(of: current),
              index + 1 < edit.segments.count else {
            playingSegmentID = nil
            onPlayingChange?(false)
            return
        }
        let next = edit.segments[index + 1]
        isAdvancing = true
        playingSegmentID = next.id
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.seek(to: Self.time(next.start), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.isAdvancing, self.playingSegmentID == next.id else { return }
                self.isAdvancing = false
                guard finished else {
                    self.onPlayingChange?(self.isPlaying)
                    return
                }
                self.player.currentItem?.forwardPlaybackEndTime = Self.time(next.end)
                self.player.playImmediately(atRate: self.rate(at: next.start))
            }
        }
    }

    /// Pauses are reported a moment late, so the stop between segments
    /// doesn't flash the Play/Pause key.
    private func playingStatusDidChange() {
        guard !isPlaying else {
            onPlayingChange?(true)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.onPlayingChange?(self.isPlaying)
        }
    }

    // MARK: Loading

    private func load(_ url: URL) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration), !Task.isCancelled, let self else { return }
            let seconds = Self.seconds(duration)
            var edit = CaptureViewerVideoEdit(duration: seconds)
            for time in self.carriedKeyframeTimes {
                edit.insertKeyframe(at: min(time, seconds))
            }
            self.carriedKeyframeTimes = []
            self.edit = edit
            self.audioTrack = try? await asset.loadTracks(withMediaType: .audio).first
            self.updateAudioMix()
            self.onLoad?(url, edit)
            if self.playsWhenLoaded {
                self.playsWhenLoaded = false
                self.play()
            }
            let thumbnails = await Self.thumbnails(of: asset, duration: seconds)
            guard !Task.isCancelled else { return }
            self.onThumbnails?(thumbnails)
            if self.audioTrack != nil {
                let waveform = await Self.waveform(of: url, duration: seconds)
                guard !Task.isCancelled else { return }
                self.onWaveform?(waveform)
            }
        }
    }

    /// Plays the sound at the edit's volumes: each steady chunk of the
    /// source ramps evenly from its start volume to its end volume.
    private func updateAudioMix() {
        guard let audioTrack, let item = player.currentItem else { return }
        guard edit.isVolumeEdited else {
            item.audioMix = nil
            return
        }
        let parameters = AVMutableAudioMixInputParameters(track: audioTrack)
        for chunk in edit.speedChunks {
            parameters.setVolumeRamp(
                fromStartVolume: Float(chunk.volumeStart),
                toEndVolume: Float(chunk.volumeEnd),
                timeRange: CMTimeRange(start: Self.time(chunk.start), end: Self.time(chunk.end))
            )
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        item.audioMix = mix
    }

    /// The loudest sample in each of many short steps across the video,
    /// scaled so the loudest step is 1. Read at a low rate; it's only drawn.
    private nonisolated static func waveform(of url: URL, duration: Double) async -> [Float] {
        let asset = AVURLAsset(url: url)
        guard duration > 0,
              let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let sampleRate = 8000.0
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: sampleRate,
        ])
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }
        let count = max(100, min(3000, Int(duration * 80)))
        let samplesPerStep = max(1, sampleRate * duration / Double(count))
        var peaks = [Float](repeating: 0, count: count)
        var sampleIndex = 0
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Int16](repeating: 0, count: length / 2)
            samples.withUnsafeMutableBytes { bytes in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
            }
            for sample in samples {
                let step = min(count - 1, Int(Double(sampleIndex) / samplesPerStep))
                peaks[step] = max(peaks[step], abs(Float(sample)) / Float(Int16.max))
                sampleIndex += 1
            }
        }
        let loudest = max(peaks.max() ?? 0, 0.05)
        return peaks.map { min(1, $0 / loudest) }
    }

    /// Evenly spaced frames for the timeline's strips.
    private nonisolated static func thumbnails(of asset: AVURLAsset, duration: Double) async -> [CGImage] {
        guard duration > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        let count = 40
        let tolerance = CMTime(seconds: min(0.25, duration / Double(count * 2)), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let times = (0..<count).map { index in
            CMTime(seconds: duration * (Double(index) + 0.5) / Double(count), preferredTimescale: 600)
        }
        var images = [CGImage?](repeating: nil, count: count)
        for await result in generator.images(for: times) {
            guard let index = times.firstIndex(of: result.requestedTime) else { continue }
            images[index] = try? result.image
        }
        return images.compactMap { $0 }
    }

    // MARK: Saving

    enum SaveError: LocalizedError {
        case exportUnavailable

        var errorDescription: String? {
            "This video can't be edited."
        }
    }

    /// Joins the kept segments at their speeds, with `markup` (placed as on
    /// a video `naturalMediaSize` points big) drawn in, puts the result in
    /// place (named `stem`, if given) and shows it. Returns where it was saved.
    func save(
        renamingTo stem: String? = nil,
        markup: [CaptureViewerAnnotation] = [],
        naturalMediaSize: CGSize = .zero
    ) async throws -> URL {
        pause()
        let source = url
        let edit = edit
        var overlay: CaptureViewerMarkupOverlay?
        if !markup.isEmpty {
            let asset = AVURLAsset(url: source)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw SaveError.exportUnavailable }
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let turned = CGRect(origin: .zero, size: size).applying(transform)
            let rate = (try? await track.load(.nominalFrameRate)) ?? 30
            overlay = CaptureViewerMarkupOverlay.make(
                markup: markup,
                naturalMediaSize: naturalMediaSize,
                renderSize: CGSize(width: abs(turned.width).rounded(), height: abs(turned.height).rounded()),
                frameRate: Int32(min(max(rate.rounded(), 24), 60)),
                edit: edit
            )
        }
        let ranges = edit.segments.map { CMTimeRange(start: Self.time($0.start), end: Self.time($0.end)) }
        // Where each steady-speed chunk sits once the segments are joined,
        // and how long it should last; and its volume once it plays there.
        var retimes: [(range: CMTimeRange, duration: CMTime)] = []
        var volumes: [(range: CMTimeRange, start: Float, end: Float)] = []
        if edit.isVolumeEdited {
            var offset = 0.0
            for chunk in edit.speedChunks {
                volumes.append((
                    CMTimeRange(start: Self.time(offset), duration: Self.time(chunk.outputLength)),
                    Float(chunk.volumeStart),
                    Float(chunk.volumeEnd)
                ))
                offset += chunk.outputLength
            }
        }
        if edit.isRetimed {
            var offset = 0.0
            for segment in edit.segments {
                for chunk in edit.speedChunks where chunk.start >= segment.start - 0.000_001 && chunk.end <= segment.end + 0.000_001 {
                    retimes.append((
                        CMTimeRange(start: Self.time(offset + chunk.start - segment.start), duration: Self.time(chunk.end - chunk.start)),
                        Self.time(chunk.outputLength)
                    ))
                }
                offset += segment.length
            }
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SnapTrim", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pathExtension = source.pathExtension.isEmpty ? "mp4" : source.pathExtension
        let output = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(pathExtension)
        let fileType: AVFileType = pathExtension.lowercased() == "mov" ? .mov : .mp4
        try await Self.export(source, ranges: ranges, retimes: retimes, volumes: volumes, overlay: overlay, to: output, as: fileType)
        let saved = try await Task.detached(priority: .userInitiated) {
            try MediaFileStore.publishEditedRecording(output, replacing: source, stem: stem)
        }.value
        url = saved
        // Keyframes follow the video into the saved file, back at 1× now
        // that their speeds are part of it.
        carriedKeyframeTimes = edit.keyframesAfterSaving()
        // Nothing left unsaved, even before the saved file finishes loading.
        self.edit = CaptureViewerVideoEdit(duration: edit.length)
        let item = AVPlayerItem(url: saved)
        item.audioTimePitchAlgorithm = .spectral
        audioTrack = nil
        player.replaceCurrentItem(with: item)
        load(saved)
        return saved
    }

    /// Without speed or volume changes the frames are copied as they are;
    /// changed timing or sound has to be encoded afresh.
    private nonisolated static func export(
        _ source: URL,
        ranges: [CMTimeRange],
        retimes: [(range: CMTimeRange, duration: CMTime)],
        volumes: [(range: CMTimeRange, start: Float, end: Float)],
        overlay: CaptureViewerMarkupOverlay?,
        to output: URL,
        as fileType: AVFileType
    ) async throws {
        let asset = AVURLAsset(url: source)
        let composition = AVMutableComposition()
        var cursor = CMTime.zero
        for range in ranges {
            try await composition.insertTimeRange(range, of: asset, at: cursor)
            cursor = cursor + range.duration
        }
        // Last first, so each scaling leaves the earlier positions as they were.
        for retime in retimes.reversed() where abs(retime.range.duration.seconds - retime.duration.seconds) > 0.000_01 {
            composition.scaleTimeRange(retime.range, toDuration: retime.duration)
        }
        if let transform = try? await asset.loadTracks(withMediaType: .video).first?.load(.preferredTransform) {
            composition.tracks.first { $0.mediaType == .video }?.preferredTransform = transform
        }
        let preset = retimes.isEmpty && volumes.isEmpty && overlay == nil
            ? AVAssetExportPresetPassthrough
            : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw SaveError.exportUnavailable
        }
        session.audioTimePitchAlgorithm = .spectral
        if !retimes.isEmpty || overlay != nil {
            // Sped-up stretches pack frames closer than the encoder takes;
            // a steady frame rate (the source's) keeps the frames it needs.
            let video = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: composition)
            let rate = (try? await asset.loadTracks(withMediaType: .video).first?.load(.nominalFrameRate)) ?? 30
            video.frameDuration = CMTime(value: 1, timescale: overlay?.frameRate ?? CMTimeScale(min(max(rate.rounded(), 24), 60)))
            if let overlay {
                video.renderSize = overlay.renderSize
                video.animationTool = overlay.tool
            }
            session.videoComposition = video
        }
        if !volumes.isEmpty, let audio = composition.tracks.first(where: { $0.mediaType == .audio }) {
            let parameters = AVMutableAudioMixInputParameters(track: audio)
            for volume in volumes {
                parameters.setVolumeRamp(fromStartVolume: volume.start, toEndVolume: volume.end, timeRange: volume.range)
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = [parameters]
            session.audioMix = mix
        }
        do {
            try await session.export(to: output, as: fileType)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    // MARK: Time

    private nonisolated static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 6000)
    }

    private nonisolated static func seconds(_ time: CMTime) -> Double {
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite ? seconds : 0
    }
}
