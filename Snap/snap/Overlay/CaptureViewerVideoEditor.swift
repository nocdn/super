//
//  CaptureViewerVideoEditor.swift
//  snap
//
//  Playback and editing for a video in the viewer. Playing previews the
//  edit: each kept segment in turn, from the playhead if it is in one,
//  jumping over what was trimmed or deleted and stopping at the end.
//  Saving joins the kept segments without re-encoding, puts the result in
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
            MainActor.assumeIsolated { self?.onTimeChange?(Self.seconds(time)) }
        }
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
        self.edit = edit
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
            player.play()
            return
        }
        player.currentItem?.forwardPlaybackEndTime = .invalid
        player.seek(to: Self.time(segment.start), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, finished, self.playingSegmentID == segment.id else { return }
                self.player.currentItem?.forwardPlaybackEndTime = Self.time(segment.end)
                self.player.play()
            }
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
                self.player.play()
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
            self.onLoad?(url, edit)
            if self.playsWhenLoaded {
                self.playsWhenLoaded = false
                self.play()
            }
            let thumbnails = await Self.thumbnails(of: asset, duration: seconds)
            guard !Task.isCancelled else { return }
            self.onThumbnails?(thumbnails)
        }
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

    /// Joins the kept segments (without re-encoding), puts the result in
    /// place and shows it. Returns where it was saved.
    func save() async throws -> URL {
        pause()
        let source = url
        let ranges = edit.segments.map { CMTimeRange(start: Self.time($0.start), end: Self.time($0.end)) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SnapTrim", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pathExtension = source.pathExtension.isEmpty ? "mp4" : source.pathExtension
        let output = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(pathExtension)
        let fileType: AVFileType = pathExtension.lowercased() == "mov" ? .mov : .mp4
        try await Self.export(source, ranges: ranges, to: output, as: fileType)
        let saved = try await Task.detached(priority: .userInitiated) {
            try MediaFileStore.publishEditedRecording(output, replacing: source)
        }.value
        url = saved
        // Keyframes follow the video into the saved file.
        carriedKeyframeTimes = edit.keyframes.compactMap { edit.outputTime(of: $0.time) }
        player.replaceCurrentItem(with: AVPlayerItem(url: saved))
        load(saved)
        return saved
    }

    private nonisolated static func export(
        _ source: URL,
        ranges: [CMTimeRange],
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
        if let transform = try? await asset.loadTracks(withMediaType: .video).first?.load(.preferredTransform) {
            composition.tracks.first { $0.mediaType == .video }?.preferredTransform = transform
        }
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw SaveError.exportUnavailable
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
        CMTime(seconds: seconds, preferredTimescale: 600)
    }

    private nonisolated static func seconds(_ time: CMTime) -> Double {
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite ? seconds : 0
    }
}
