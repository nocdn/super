//
//  CaptureViewerVideoEditor.swift
//  snap
//
//  Playback and editing for a video in the viewer. Playing previews the
//  edit: each kept segment in turn, from the playhead if it is in one,
//  jumping over what was trimmed or deleted and stopping at the end, at
//  the speeds the keyframes and the whole video set (followed live; audio
//  keeps its pitch) and volumes. Saving joins the kept segments, without
//  re-encoding unless speeds, volumes, the crop or markup changed (markup
//  is drawn into the frames, see CaptureViewerMarkupOverlay; the crop,
//  following its keyframes frame by frame, sets the saved video's size),
//  puts the result in place of the original (see
//  MediaFileStore.publishEditedRecording) and reloads.
//
//  Sound files play and save the same way, without frames. Each sound
//  track plays at its own volume too.
//
//  Sound tracks laid in from other files play from a composition of the
//  source and them, each from its place, in the source's own time (so
//  playing the edit works just the same); without any, the source plays
//  as it is. Saving mixes every track into one.
//
//  A save can also change the format, edits and all, in one go: which way
//  it's written for each format is CaptureViewerSavePlan's.
//

import AVFoundation
import AppKit

@MainActor
final class CaptureViewerVideoEditor {
    let player: AVPlayer
    private(set) var url: URL
    /// Sound alone: saved as sound, whatever else the file holds (an
    /// .m4a's cover art can be a video track).
    let isAudio: Bool
    private(set) var edit = CaptureViewerVideoEdit(duration: 0)

    /// A file finished loading (on open, and after a save), with a fresh edit.
    var onLoad: ((URL, CaptureViewerVideoEdit) -> Void)?
    var onTimeChange: ((Double) -> Void)?
    var onPlayingChange: ((Bool) -> Void)?
    var onThumbnails: (([CGImage]) -> Void)?
    /// Loudness across the whole video, 0 to 1 per step, for each sound
    /// track's lane.
    var onWaveforms: (([[Float]]) -> Void)?
    /// The same across a track laid in, for its lane.
    var onAddedWaveform: ((UUID, [Float]) -> Void)?

    /// Sound is played (and saved) through a mix that follows the edit's
    /// volumes, each track at its own.
    private var audioTracks: [AVAssetTrack] = []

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
    /// Builds what plays once tracks are laid in (or taken out).
    private var itemTask: Task<Void, Never>?
    /// Added tracks whose waveforms have been read (or are being read).
    private var readWaveformIDs: Set<UUID> = []

    init(player: AVPlayer, url: URL, isAudio: Bool) {
        self.player = player
        self.url = url
        self.isAudio = isAudio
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
        itemTask?.cancel()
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
            || edit.trackVolumes != self.edit.trackVolumes
        let tracksChanged = edit.addedTracks != self.edit.addedTracks
        self.edit = edit
        if tracksChanged {
            rebuildItem()
            readWaveforms(of: edit.addedTracks)
        } else if volumeChanged {
            updateAudioMix()
        }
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
            let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            guard !Task.isCancelled else { return }
            let seconds = Self.seconds(duration)
            var edit = CaptureViewerVideoEdit(duration: seconds, audioTracks: audioTracks.count, growsWithAddedTracks: self.isAudio)
            for time in self.carriedKeyframeTimes {
                edit.insertKeyframe(at: min(time, seconds))
            }
            self.carriedKeyframeTimes = []
            self.edit = edit
            self.audioTracks = audioTracks
            self.updateAudioMix()
            self.onLoad?(url, edit)
            if self.playsWhenLoaded {
                self.playsWhenLoaded = false
                self.play()
            }
            if !self.isAudio {
                let thumbnails = await Self.thumbnails(of: asset, duration: seconds)
                guard !Task.isCancelled else { return }
                self.onThumbnails?(thumbnails)
            }
            if !audioTracks.isEmpty {
                let waveforms = await Self.waveforms(of: url, tracks: audioTracks.count, duration: seconds)
                guard !Task.isCancelled else { return }
                self.onWaveforms?(waveforms)
            }
        }
    }

    /// Plays the sound at the edit's volumes: each steady chunk of the
    /// source ramps evenly from its start volume to its end volume, on
    /// every track, times the track's own volume.
    private func updateAudioMix() {
        guard !audioTracks.isEmpty, let item = player.currentItem else { return }
        guard edit.isVolumeEdited else {
            item.audioMix = nil
            return
        }
        let chunks = edit.speedChunks
        let mix = AVMutableAudioMix()
        mix.inputParameters = audioTracks.enumerated().map { index, track in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            let gain = edit.trackVolume(index)
            for chunk in chunks {
                parameters.setVolumeRamp(
                    fromStartVolume: Float(chunk.volumeStart * gain),
                    toEndVolume: Float(chunk.volumeEnd * gain),
                    timeRange: CMTimeRange(start: Self.time(chunk.start), end: Self.time(chunk.end))
                )
            }
            return parameters
        }
        item.audioMix = mix
    }

    /// Plays the source with the added tracks (or just the source, without
    /// any), once built.
    private func rebuildItem() {
        itemTask?.cancel()
        let url = url
        let added = edit.addedTracks
        let duration = edit.duration
        let includesFrames = !isAudio
        itemTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            let item: AVPlayerItem
            let tracks: [AVAssetTrack]
            if added.isEmpty {
                guard let sound = try? await asset.loadTracks(withMediaType: .audio) else { return }
                item = AVPlayerItem(asset: asset)
                tracks = sound
            } else {
                guard let (composition, sound) = try? await Self.composition(
                    of: asset,
                    adding: added,
                    ranges: [CMTimeRange(start: .zero, end: Self.time(duration))],
                    retimes: [],
                    includesFrames: includesFrames
                ) else { return }
                item = AVPlayerItem(asset: composition)
                tracks = sound
            }
            guard !Task.isCancelled, let self, self.edit.addedTracks == added else { return }
            self.swap(to: item, audioTracks: tracks)
        }
    }

    /// Plays `item` in place of what's playing, from the same time, and on
    /// if it was playing (the Play key holding still meanwhile).
    private func swap(to item: AVPlayerItem, audioTracks: [AVAssetTrack]) {
        let time = player.currentTime()
        let wasPlaying = isPlaying
        playingSegmentID = nil
        isAdvancing = wasPlaying
        player.pause()
        item.audioTimePitchAlgorithm = .spectral
        self.audioTracks = audioTracks
        player.replaceCurrentItem(with: item)
        updateAudioMix()
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.isAdvancing, self.player.currentItem === item else { return }
                self.isAdvancing = false
                guard finished else {
                    self.onPlayingChange?(self.isPlaying)
                    return
                }
                self.play()
            }
        }
    }

    /// Reads each newly added track's waveform, once, off the main thread.
    private func readWaveforms(of added: [CaptureViewerAddedTrack]) {
        for track in added where readWaveformIDs.insert(track.id).inserted {
            Task { [weak self] in
                let peaks = await Task.detached(priority: .utility) {
                    await Self.waveform(of: track.url, track: track.track, duration: track.available)
                }.value
                self?.onAddedWaveform?(track.id, peaks)
            }
        }
    }

    /// Each sound track's waveform, read side by side.
    private nonisolated static func waveforms(of url: URL, tracks count: Int, duration: Double) async -> [[Float]] {
        await withTaskGroup(of: (Int, [Float]).self) { group in
            for index in 0..<count {
                group.addTask { (index, await waveform(of: url, track: index, duration: duration)) }
            }
            var waveforms = [[Float]](repeating: [], count: count)
            for await (index, peaks) in group {
                waveforms[index] = peaks
            }
            return waveforms
        }
    }

    /// The loudest sample in each of many short steps across one track,
    /// scaled so the loudest step is 1. Read at a low rate; it's only drawn.
    private nonisolated static func waveform(of url: URL, track index: Int, duration: Double) async -> [Float] {
        let asset = AVURLAsset(url: url)
        guard duration > 0,
              let tracks = try? await asset.loadTracks(withMediaType: .audio),
              tracks.indices.contains(index),
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let track = tracks[index]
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
        case formatUnavailable(String)

        var errorDescription: String? {
            switch self {
            case .exportUnavailable: return "This video can't be edited."
            case .formatUnavailable(let pathExtension): return "Snap can't save this as .\(pathExtension)."
            }
        }
    }

    /// Joins the kept segments at their speeds, with `markup` (placed as on
    /// a video `naturalMediaSize` points big) drawn in, puts the result in
    /// place (named `stem`, if given, in `pathExtension`'s format, if
    /// given) and shows it. Returns where it was saved. `keepingOriginal`
    /// leaves the file as it was, saving a new one beside it.
    func save(
        renamingTo stem: String? = nil,
        as pathExtension: String? = nil,
        markup: [CaptureViewerAnnotation] = [],
        naturalMediaSize: CGSize = .zero,
        keepingOriginal: Bool = false,
        progress: @escaping @MainActor (Double) -> Void = { _ in }
    ) async throws -> URL {
        pause()
        // From whichever step is writing, back on the main thread.
        let report: @Sendable (Double) -> Void = { fraction in
            Task { @MainActor in progress(fraction) }
        }
        let source = url
        let edit = edit
        let targetExtension = pathExtension ?? (source.pathExtension.isEmpty && !isAudio ? "mp4" : source.pathExtension)
        guard let plan = CaptureViewerSavePlan.make(
            isAudio: isAudio,
            sourceExtension: source.pathExtension,
            targetExtension: targetExtension,
            reencodesSound: edit.isRetimed || edit.isVolumeEdited,
            mixesTracks: !edit.addedTracks.isEmpty,
            hasFFmpeg: FinderMediaConversionService.ffmpegURL != nil
        ) else { throw SaveError.formatUnavailable(targetExtension) }
        var overlay: CaptureViewerMarkupOverlay?
        var cropPlan: CaptureViewerCropPlan?
        if !isAudio, !markup.isEmpty || edit.isCropped {
            let asset = AVURLAsset(url: source)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw SaveError.exportUnavailable }
            let size = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let turned = CGRect(origin: .zero, size: size).applying(transform)
            let rate = (try? await track.load(.nominalFrameRate)) ?? 30
            let videoSize = CGSize(width: abs(turned.width).rounded(), height: abs(turned.height).rounded())
            let renderSize = edit.isCropped ? edit.renderSize(forVideoOfSize: videoSize) : videoSize
            let frameRate = Int32(min(max(rate.rounded(), 24), 60))
            if !markup.isEmpty {
                overlay = CaptureViewerMarkupOverlay.make(
                    markup: markup,
                    naturalMediaSize: naturalMediaSize,
                    videoSize: videoSize,
                    renderSize: renderSize,
                    frameRate: frameRate,
                    edit: edit
                )
            }
            if edit.isCropped {
                cropPlan = CaptureViewerCropPlan(videoSize: videoSize, renderSize: renderSize, frameRate: frameRate, edit: edit)
            }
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
        let output: URL
        switch plan {
        case .video(let container):
            output = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(targetExtension)
            // A GIF is drawn from the edit exported as MPEG-4 first.
            let movie = container == .gif
                ? folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("mp4")
                : output
            defer { if movie != output { try? FileManager.default.removeItem(at: movie) } }
            try await Self.export(
                source,
                adding: edit.addedTracks,
                ranges: ranges,
                retimes: retimes,
                volumes: volumes,
                trackVolumes: edit.trackVolumes,
                overlay: overlay,
                cropPlan: cropPlan,
                to: movie,
                as: container.fileType,
                // Drawing a GIF's frames takes longer than the export.
                progress: { report(movie != output ? $0 * 0.25 : $0) }
            )
            if movie != output {
                _ = try await GIFRecordingExporter.convert(
                    mp4URL: movie,
                    destinationURL: output,
                    progress: { report(0.25 + $0 * 0.75) }
                )
            }
        case .audio(let route):
            output = try await Self.exportSound(
                source,
                adding: edit.addedTracks,
                ranges: ranges,
                retimes: retimes,
                volumes: volumes,
                trackVolumes: edit.trackVolumes,
                route: route,
                as: targetExtension,
                in: folder,
                progress: report
            )
        }
        let saved = try await Task.detached(priority: .userInitiated) {
            try MediaFileStore.publishEditedRecording(
                output,
                replacing: source,
                stem: stem,
                pathExtension: output.pathExtension,
                keepingOriginal: keepingOriginal
            )
        }.value
        url = saved
        // The player can't show a GIF: the window reopens it as one.
        guard plan != .video(.gif) else { return saved }
        // Keyframes follow the video into the saved file, back at 1× now
        // that their speeds are part of it.
        carriedKeyframeTimes = edit.keyframesAfterSaving()
        // Nothing left unsaved, even before the saved file finishes loading.
        self.edit = CaptureViewerVideoEdit(duration: edit.length)
        let item = AVPlayerItem(url: saved)
        item.audioTimePitchAlgorithm = .spectral
        itemTask?.cancel()
        audioTracks = []
        player.replaceCurrentItem(with: item)
        load(saved)
        return saved
    }

    /// Exported once into `fileType`'s container. Without speed, volume,
    /// crop or markup changes (or tracks `added`) every frame and sound
    /// track is copied as it is (if the container takes them); otherwise
    /// they're encoded afresh, the sound mixed into one track.
    nonisolated static func export(
        _ source: URL,
        adding added: [CaptureViewerAddedTrack],
        ranges: [CMTimeRange],
        retimes: [(range: CMTimeRange, duration: CMTime)],
        volumes: [(range: CMTimeRange, start: Float, end: Float)],
        trackVolumes: [Double],
        overlay: CaptureViewerMarkupOverlay?,
        cropPlan: CaptureViewerCropPlan?,
        to output: URL,
        as fileType: AVFileType,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let asset = AVURLAsset(url: source)
        let (composition, sourceAudioTracks) = try await Self.composition(of: asset, adding: added, ranges: ranges, retimes: retimes, includesFrames: true)
        let (audioTracks, trackVolumes) = CaptureViewerExportTracks.removeEmpty(
            from: composition, audioTracks: sourceAudioTracks, trackVolumes: trackVolumes
        )
        var mix = audioMix(for: audioTracks, volumes: volumes, trackVolumes: trackVolumes)
        // Players often play just the first sound track, and an export
        // keeps each apart: with tracks laid in, they're all mixed into
        // one first (uncompressed, beside the output), in their place.
        var mixed: URL?
        defer { mixed.map { try? FileManager.default.removeItem(at: $0) } }
        if !added.isEmpty, !audioTracks.isEmpty {
            let file = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
            mixed = file
            try await render(composition, tracks: audioTracks, audioMix: mix, to: file, as: .caf)
            audioTracks.forEach(composition.removeTrack)
            let mixedAsset = AVURLAsset(url: file)
            guard let source = try await mixedAsset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw SaveError.exportUnavailable
            }
            try track.insertTimeRange(try await source.load(.timeRange), of: source, at: .zero)
            withExtendedLifetime(mixedAsset) {}
            mix = nil
        }
        var preset = AVAssetExportPresetHighestQuality
        if retimes.isEmpty, volumes.isEmpty, added.isEmpty, overlay == nil, cropPlan == nil,
           await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetPassthrough, with: composition, outputFileType: fileType) {
            preset = AVAssetExportPresetPassthrough
        }
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw SaveError.exportUnavailable
        }
        session.audioTimePitchAlgorithm = .spectral
        if !retimes.isEmpty || overlay != nil || cropPlan != nil {
            // Sped-up stretches pack frames closer than the encoder takes;
            // a steady frame rate (the source's) keeps the frames it needs.
            let video = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: composition)
            let rate = (try? await asset.loadTracks(withMediaType: .video).first?.load(.nominalFrameRate)) ?? 30
            video.frameDuration = CMTime(
                value: 1,
                timescale: overlay?.frameRate ?? cropPlan?.frameRate ?? CMTimeScale(min(max(rate.rounded(), 24), 60))
            )
            if let overlay {
                video.renderSize = overlay.renderSize
                video.animationTool = overlay.tool
            }
            // Each frame shows its crop, filling the saved (cropped) size.
            if let cropPlan, let track = composition.tracks.first(where: { $0.mediaType == .video }) {
                video.renderSize = cropPlan.renderSize
                let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                for change in cropPlan.changes() {
                    layer.setTransform(cropPlan.transform(for: change.crop, turnedBy: track.preferredTransform), at: change.time)
                }
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
                instruction.layerInstructions = [layer]
                video.instructions = [instruction]
            }
            session.videoComposition = video
        }
        session.audioMix = mix
        try await export(session, to: output, as: fileType, progress: progress)
    }

    /// Sound alone (with any tracks `added`), written by `route` as a
    /// `pathExtension` file in `folder` (see CaptureViewerSavePlan).
    /// Returns the file made.
    nonisolated static func exportSound(
        _ source: URL,
        adding added: [CaptureViewerAddedTrack],
        ranges: [CMTimeRange],
        retimes: [(range: CMTimeRange, duration: CMTime)],
        volumes: [(range: CMTimeRange, start: Float, end: Float)],
        trackVolumes: [Double],
        route: CaptureViewerSavePlan.AudioRoute,
        as pathExtension: String,
        in folder: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let (composition, sourceTracks) = try await Self.composition(
            of: AVURLAsset(url: source),
            adding: added,
            ranges: ranges,
            retimes: retimes,
            includesFrames: false
        )
        let (tracks, trackVolumes) = CaptureViewerExportTracks.removeEmpty(
            from: composition, audioTracks: sourceTracks, trackVolumes: trackVolumes
        )
        let mix = audioMix(for: tracks, volumes: volumes, trackVolumes: trackVolumes)
        let output = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(pathExtension)
        switch route {
        case .copy(let container):
            guard try await copy(composition, to: output, as: container.fileType, progress: progress) else {
                throw SaveError.formatUnavailable(pathExtension)
            }
        case .pcm(let container, let triesCopy):
            if triesCopy, try await copy(composition, to: output, as: container.fileType, progress: progress) { return output }
            try await render(composition, tracks: tracks, audioMix: mix, to: output, as: container, progress: progress)
        case .aac(let triesCopy):
            // MPEG-4 sound copies as .mp4, the same file under another
            // name: AVFoundation won't copy edits straight into .m4a.
            if triesCopy, try await copy(composition, to: output, as: .mp4, progress: progress) { return output }
            guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
                throw SaveError.exportUnavailable
            }
            session.audioTimePitchAlgorithm = .spectral
            session.audioMix = mix
            try await export(session, to: output, as: .m4a, progress: progress)
        case .converted:
            let rendered = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("wav")
            // The conversion after says nothing of how far it's got.
            try await render(composition, tracks: tracks, audioMix: mix, to: rendered, as: .wav, progress: progress.map { report in { @Sendable in report($0 * 0.8) } })
            let converted = try await converted(rendered, to: pathExtension)
            progress?(1)
            return converted
        }
        return output
    }

    /// The composition copied into `fileType` without encoding; `false`
    /// (writing nothing) if that format won't take its sound as it is.
    private nonisolated static func copy(
        _ composition: AVComposition,
        to output: URL,
        as fileType: AVFileType,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> Bool {
        guard await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetPassthrough, with: composition, outputFileType: fileType),
              let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(fileType) else { return false }
        try await export(session, to: output, as: fileType, progress: progress)
        return true
    }

    /// Every sound track mixed (at `audioMix`'s volumes, keeping its pitch
    /// where sped up) into one uncompressed track, at the source's sample
    /// rate and bit depth: nothing is lost that the source had.
    private nonisolated static func render(
        _ composition: AVComposition,
        tracks: [AVAssetTrack],
        audioMix: AVAudioMix?,
        to output: URL,
        as container: CaptureViewerSavePlan.AudioContainer,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let length = CMTimeGetSeconds(try await composition.load(.duration))
        var sampleRate = 0.0
        var channels = 1
        var bitDepth = 16
        var isFloat = false
        for track in tracks {
            for description in try await track.load(.formatDescriptions) {
                guard let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else { continue }
                sampleRate = max(sampleRate, format.mSampleRate)
                channels = max(channels, Int(format.mChannelsPerFrame))
                bitDepth = max(bitDepth, sourceBitDepth(of: format))
                isFloat = isFloat || (format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0)
            }
        }
        // AIFF holds whole numbers only, and AVFoundation writes WAV so too.
        if container == .aiff || container == .wav, isFloat {
            isFloat = false
            bitDepth = 32
        }
        let bigEndian = container == .aiff || container == .aifc
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate > 0 ? sampleRate : 44_100,
            // More than two channels would need a layout to say which is which.
            AVNumberOfChannelsKey: min(channels, 2),
            AVLinearPCMBitDepthKey: isFloat ? 32 : (bitDepth <= 16 ? 16 : bitDepth <= 24 ? 24 : 32),
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: bigEndian,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let reader = try AVAssetReader(asset: composition)
        let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        mixOutput.audioMix = audioMix
        mixOutput.audioTimePitchAlgorithm = .spectral
        guard reader.canAdd(mixOutput) else { throw SaveError.exportUnavailable }
        reader.add(mixOutput)
        let writer = try AVAssetWriter(outputURL: output, fileType: container.fileType)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw SaveError.exportUnavailable }
        writer.add(input)
        guard reader.startReading(), writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? reader.error ?? SaveError.exportUnavailable
        }
        writer.startSession(atSourceTime: .zero)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "snap.sound-render")) {
                while input.isReadyForMoreMediaData {
                    guard let buffer = mixOutput.copyNextSampleBuffer(), input.append(buffer) else {
                        input.markAsFinished()
                        done.resume()
                        return
                    }
                    if let progress, length > 0 {
                        progress(CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(buffer)) / length)
                    }
                }
            }
        }
        if reader.status != .completed {
            reader.cancelReading()
            writer.cancelWriting()
        } else {
            await writer.finishWriting()
        }
        guard reader.status == .completed, writer.status == .completed else {
            try? FileManager.default.removeItem(at: output)
            throw writer.error ?? reader.error ?? SaveError.exportUnavailable
        }
    }

    /// The bits each sample had before any compression (16 for lossy sound).
    private nonisolated static func sourceBitDepth(of format: AudioStreamBasicDescription) -> Int {
        switch format.mFormatID {
        case kAudioFormatLinearPCM:
            return Int(format.mBitsPerChannel)
        case kAudioFormatFLAC, kAudioFormatAppleLossless:
            // The source's depth is kept in the flags.
            switch format.mFormatFlags {
            case 1: return 16
            case 2, 3: return 24
            case 4: return 32
            default: return 16
            }
        default:
            return 16
        }
    }

    /// `file` converted to `pathExtension`'s format beside it (see
    /// FinderMediaConversionService). The file goes once it's converted.
    private nonisolated static func converted(_ file: URL, to pathExtension: String) async throws -> URL {
        defer { try? FileManager.default.removeItem(at: file) }
        guard let format = FinderMediaConversionService.Format(rawValue: pathExtension.lowercased()) else {
            throw SaveError.formatUnavailable(pathExtension)
        }
        let converted = try await FinderMediaConversionService.convertCopy(sourceURL: file, to: format).convertedURL
        guard converted.pathExtension != pathExtension else { return converted }
        let output = converted.deletingPathExtension().appendingPathExtension(pathExtension)
        try FileManager.default.moveItem(at: converted, to: output)
        return output
    }

    /// The kept ranges joined, each steady-speed chunk stretched to how
    /// long it plays: a track for each of the source's sound tracks (and,
    /// with `includesFrames`, its frames), and for each track `added`
    /// from its place, so none can swap places with another. Returns the
    /// sound tracks too, the source's in its order, then the added ones.
    private nonisolated static func composition(
        of asset: AVURLAsset,
        adding added: [CaptureViewerAddedTrack],
        ranges: [CMTimeRange],
        retimes: [(range: CMTimeRange, duration: CMTime)],
        includesFrames: Bool
    ) async throws -> (AVMutableComposition, [AVMutableCompositionTrack]) {
        let composition = AVMutableComposition()
        let frames = includesFrames ? try await asset.loadTracks(withMediaType: .video) : []
        let sound = try await asset.loadTracks(withMediaType: .audio)
        // Each of the source's tracks from its start; each added one from
        // its offset, as much of its file as it keeps, from its inset.
        // (A track needs its asset kept while it's read.)
        var placed = (frames + sound).map { (track: $0, offset: CMTime.zero, inset: CMTime.zero, length: CMTime?.none) }
        var assets: [AVURLAsset] = []
        for track in added {
            let asset = AVURLAsset(url: track.url)
            assets.append(asset)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard tracks.indices.contains(track.track) else { throw SaveError.exportUnavailable }
            placed.append((tracks[track.track], Self.time(track.offset), Self.time(track.inset), Self.time(track.length)))
        }
        var audioTracks: [AVMutableCompositionTrack] = []
        for (source, offset, inset, length) in placed {
            guard let track = composition.addMutableTrack(withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw SaveError.exportUnavailable
            }
            let own = try await source.load(.timeRange)
            let rest = own.duration - inset
            let available = CMTimeRange(start: own.start + offset, duration: length.map { CMTimeMinimum($0, rest) } ?? rest)
            var cursor = CMTime.zero
            for range in ranges {
                // A track shorter than the file leaves a gap.
                let kept = range.intersection(available)
                if !kept.isEmpty {
                    try track.insertTimeRange(
                        CMTimeRange(start: kept.start - offset + inset, duration: kept.duration),
                        of: source,
                        at: cursor + kept.start - range.start
                    )
                }
                cursor = cursor + range.duration
            }
            if source.mediaType == .video {
                track.preferredTransform = try await source.load(.preferredTransform)
            } else {
                audioTracks.append(track)
            }
        }
        withExtendedLifetime(assets) {}
        // Last first, so each scaling leaves the earlier positions as they were.
        for retime in retimes.reversed() where abs(retime.range.duration.seconds - retime.duration.seconds) > 0.000_01 {
            composition.scaleTimeRange(retime.range, toDuration: retime.duration)
        }
        return (composition, audioTracks)
    }

    /// Each sound track at `volumes`, times its own volume (by its place
    /// among the source's); `nil` when the volumes weren't changed.
    private nonisolated static func audioMix(
        for tracks: [AVAssetTrack],
        volumes: [(range: CMTimeRange, start: Float, end: Float)],
        trackVolumes: [Double]
    ) -> AVAudioMix? {
        guard !volumes.isEmpty else { return nil }
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.enumerated().map { index, track in
            let parameters = AVMutableAudioMixInputParameters(track: track)
            let gain = Float(trackVolumes.indices.contains(index) ? trackVolumes[index] : 1)
            for volume in volumes {
                parameters.setVolumeRamp(fromStartVolume: volume.start * gain, toEndVolume: volume.end * gain, timeRange: volume.range)
            }
            return parameters
        }
        return mix
    }

    private nonisolated static func export(
        _ session: AVAssetExportSession,
        to output: URL,
        as fileType: AVFileType,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        let watcher = progress.map { report in
            Task {
                for await state in session.states(updateInterval: 0.1) {
                    if case .exporting(let exporting) = state { report(exporting.fractionCompleted) }
                }
            }
        }
        defer { watcher?.cancel() }
        do {
            try await session.export(to: output, as: fileType)
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }

    // MARK: Time

    nonisolated static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 6000)
    }

    private nonisolated static func seconds(_ time: CMTime) -> Double {
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite ? seconds : 0
    }
}

/// How a crop (and its keyframes) goes into a saved video: the saved size,
/// and the part of the source each frame shows.
nonisolated struct CaptureViewerCropPlan: Sendable {
    /// The source's frames, turned upright, and the saved video's.
    let videoSize: CGSize
    let renderSize: CGSize
    let frameRate: Int32
    let edit: CaptureViewerVideoEdit

    /// The crop at each saved frame where it changes (just the first,
    /// without keyframes of its own), in the saved video's time.
    func changes() -> [(time: CMTime, crop: CGRect)] {
        guard edit.hasCropKeyframes else { return [(.zero, edit.crop)] }
        let length = edit.length
        let count = Int((length * Double(frameRate)).rounded(.up))
        var result: [(time: CMTime, crop: CGRect)] = []
        var last: CGRect?
        for frame in 0...max(0, count) {
            let time = min(Double(frame) / Double(frameRate), length)
            let crop = edit.crop(at: edit.sourceTime(atOutput: time) ?? edit.duration)
            guard crop != last else { continue }
            result.append((CMTime(value: CMTimeValue(frame), timescale: frameRate), crop))
            last = crop
        }
        return result
    }

    /// Takes the source track's frames (turned upright by `turn`) to `crop`
    /// filling the saved frame. (Video compositions count from the top.)
    func transform(for crop: CGRect, turnedBy turn: CGAffineTransform) -> CGAffineTransform {
        let scale = Self.scale(for: crop, videoSize: videoSize, renderSize: renderSize)
        return turn
            .concatenating(CGAffineTransform(translationX: -crop.minX * videoSize.width, y: -(1 - crop.maxY) * videoSize.height))
            .concatenating(CGAffineTransform(scaleX: scale.width, y: scale.height))
    }

    /// The same for a layer the source's size (counting from the bottom),
    /// as markup is drawn.
    static func layerTransform(for crop: CGRect, videoSize: CGSize, renderSize: CGSize) -> CATransform3D {
        let scale = scale(for: crop, videoSize: videoSize, renderSize: renderSize)
        let moved = CATransform3DMakeTranslation(
            -crop.minX * videoSize.width * scale.width,
            -crop.minY * videoSize.height * scale.height,
            0
        )
        return CATransform3DScale(moved, scale.width, scale.height, 1)
    }

    private static func scale(for crop: CGRect, videoSize: CGSize, renderSize: CGSize) -> CGSize {
        CGSize(
            width: renderSize.width / max(1, crop.width * videoSize.width),
            height: renderSize.height / max(1, crop.height * videoSize.height)
        )
    }
}

private extension CaptureViewerSavePlan.VideoContainer {
    nonisolated var fileType: AVFileType {
        switch self {
        case .mp4: return .mp4
        case .mov: return .mov
        case .m4v: return .m4v
        case .gif: return .mp4
        }
    }
}

private extension CaptureViewerSavePlan.AudioContainer {
    nonisolated var fileType: AVFileType {
        switch self {
        case .wav: return .wav
        case .aiff: return .aiff
        case .aifc: return .aifc
        case .caf: return .caf
        case .mov: return .mov
        }
    }
}
