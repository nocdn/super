//
//  CaptureViewerTrim.swift
//  snap
//
//  Video editing maths. An edit is a run of segments of the source video,
//  in order. Each segment owns a stretch of the source (its slot) and keeps
//  part of it, between its two trim handles. Cutting splits a segment in
//  two at a time; deleting removes one, and the rest close up. Keyframes
//  mark times of the source; those in parts cut away are kept but hidden,
//  so undoing brings them back.
//
//  Speed: each keyframe sets a speed, which ramps smoothly to the next
//  keyframe's (or holds and jumps there, if the keyframe says so) and holds
//  after the last; before the first, the video plays at 1×. Each segment's
//  own speed and the whole video's multiply that.
//
//  Volume works the same way: keyframes set it (ramping or jumping), each
//  segment's own volume and the whole video's multiply it, and a segment
//  can fade in and out at its edges. A segment's sound can be trimmed on
//  its own, shorter than its frames (never past them); the rest is silent.
//  Playback and saving both work from the same chunks of steady speed,
//  each with its volume at either end. Each sound track also has a volume
//  of its own, multiplying all that for just that track.
//
//  Sound tracks from other files can be laid in, each from a time of the
//  source on; cuts, speeds and volumes are theirs as much as the source's.
//  A video's length holds, so what runs past its end goes unheard; sound
//  alone runs on as long as its longest track, its last segment growing
//  (and shrinking back) with it. Sound dragged in is held by its middle
//  (or nearer its start, near the timeline's) and starts where it's let go.
//  Its ends trim it: its start later plays its file from further in.
//
//  Crop works the same way too: the video's own crop holds before the
//  first keyframe (and at keyframes without one of their own), each
//  keyframe can set its own, eased to the next keyframe's (or held, as
//  speed is), and the last holds to the end. Every crop keeps the shape of
//  the video's own, which is the saved video's shape.
//
//  The timeline geometry maps times to where they sit on the track.
//

import CoreGraphics
import Foundation

nonisolated struct CaptureViewerVideoSegment: Equatable, Sendable {
    let id: UUID
    /// The stretch of the source this segment owns; its handles move within it.
    var slotStart: Double
    var slotEnd: Double
    /// The part it keeps.
    var start: Double
    var end: Double
    /// Multiplies the speed of everything in it.
    var speed: Double = 1
    /// Multiplies the volume of everything in it, from 0 (silent) to 1.
    var volume: Double = 1
    var fadesIn = false
    var fadesOut = false
    /// How far the sound starts after the frames do, and ends before them.
    /// Trimming the frames keeps these, so the sound moves with them.
    var audioLead: Double = 0
    var audioTail: Double = 0

    var length: Double { end - start }
    var audioStart: Double { start + audioLead }
    var audioEnd: Double { end - audioTail }

    /// Keeps the sound inside the frames.
    mutating func fitAudio() {
        audioLead = min(max(audioLead, 0), length)
        audioTail = min(max(audioTail, 0), length - audioLead)
    }
    var slot: ClosedRange<Double> { slotStart...slotEnd }
}

nonisolated struct CaptureViewerVideoKeyframe: Equatable, Sendable {
    let id: UUID
    /// A time of the source video.
    var time: Double
    /// The speed here.
    var speed: Double = 1
    /// The volume here, from 0 to 1.
    var volume: Double = 1
    /// Eases to the next keyframe's speed and volume; otherwise holds until it.
    var ramps = true
    /// The part of the frame shown here (unit rect, origin bottom-left), or
    /// `nil` to show the video's own crop.
    var crop: CGRect? = nil
}

/// A sound track laid in from another file.
nonisolated struct CaptureViewerAddedTrack: Equatable, Sendable {
    let id: UUID
    /// The file it's from, and which of that file's sound tracks.
    let url: URL
    let track: Int
    /// What Volume calls it.
    let name: String
    /// Where it starts, a time of the source, and how long it lasts.
    var offset: Double
    var length: Double
    /// How far into its file it starts, and how much sound the file has.
    var inset: Double = 0
    let available: Double

    var end: Double { offset + length }
}

/// Part of a sound track in one segment's slot, from `from` to `to`.
nonisolated struct CaptureViewerTrackPiece: Equatable, Sendable {
    let segment: Int
    let from: Double
    let to: Double
    /// What of it the segment's sound keeps, if any.
    let kept: ClosedRange<Double>?
    /// Whether it runs to the segment's sound's start, and its end, where
    /// the handles that trim it sit.
    let holdsStart: Bool
    let holdsEnd: Bool
}

/// A stretch of the source played at one steady speed.
nonisolated struct CaptureViewerSpeedChunk: Equatable, Sendable {
    var start: Double
    var end: Double
    /// How long it lasts once played at its speed.
    var outputLength: Double
    /// The volume at its start and end; it changes evenly in between.
    var volumeStart: Double = 1
    var volumeEnd: Double = 1
}

nonisolated struct CaptureViewerVideoEdit: Equatable, Sendable {
    /// The shortest a segment can be, in seconds.
    static let minimumLength: Double = 0.2
    /// A keyframe this close to the playhead counts as on it.
    static let keyframeTolerance: Double = 0.05
    static let speedOptions: [Double] = [0.25, 0.5, 0.75, 1, 1.5, 2, 4, 8]
    static let speedRange: ClosedRange<Double> = 0.1...16
    /// Ramps play and save as steps this long, too short to notice.
    static let rampStep: Double = 0.05
    static let volumeOptions: [Double] = [0, 0.25, 0.5, 0.75, 1]
    /// How long a segment's fade in or out lasts, at most.
    static let fadeLength: Double = 0.5

    private(set) var duration: Double
    private(set) var segments: [CaptureViewerVideoSegment]
    /// In time order.
    private(set) var keyframes: [CaptureViewerVideoKeyframe] = []
    /// Multiplies every part's speed.
    private(set) var speed: Double = 1
    /// Multiplies every part's volume.
    private(set) var volume: Double = 1
    /// Each sound track's own volume, from 0 to 1, in the source's order,
    /// then the added tracks'.
    private(set) var trackVolumes: [Double]
    /// In the order they were added.
    private(set) var addedTracks: [CaptureViewerAddedTrack] = []
    /// How long the source itself runs; sound alone can run longer.
    let sourceDuration: Double
    /// Sound alone runs on for added tracks longer than it; a video doesn't.
    let growsWithAddedTracks: Bool
    /// The part of the frame shown before the first keyframe (and at any
    /// without a crop of their own); its shape is every crop's shape.
    private(set) var crop = CaptureViewerCropGeometry.full

    init(duration: Double, audioTracks: Int = 0, growsWithAddedTracks: Bool = false) {
        self.duration = max(0, duration)
        sourceDuration = self.duration
        self.growsWithAddedTracks = growsWithAddedTracks
        trackVolumes = Array(repeating: 1, count: max(0, audioTracks))
        segments = [CaptureViewerVideoSegment(
            id: UUID(),
            slotStart: 0,
            slotEnd: self.duration,
            start: 0,
            end: self.duration
        )]
    }

    /// How long the edited video runs, at its speeds.
    var length: Double { speedChunks.reduce(0) { $0 + $1.outputLength } }

    /// Whether saving would change anything.
    var isEdited: Bool {
        if isRetimed || isVolumeEdited || isCropped || !addedTracks.isEmpty { return true }
        guard segments.count == 1, let only = segments.first else { return true }
        return only.start > 0.001 || only.end < duration - 0.001
    }

    /// Whether anything kept plays at other than full volume.
    var isVolumeEdited: Bool {
        abs(volume - 1) > 0.001
            || segments.contains {
                abs($0.volume - 1) > 0.001 || $0.fadesIn || $0.fadesOut || $0.audioLead > 0.001 || $0.audioTail > 0.001
            }
            || visibleKeyframes.contains { abs($0.keyframe.volume - 1) > 0.001 }
            || trackVolumes.contains { abs($0 - 1) > 0.001 }
    }

    /// Whether anything kept plays at other than 1×.
    var isRetimed: Bool {
        abs(speed - 1) > 0.001
            || segments.contains { abs($0.speed - 1) > 0.001 }
            || visibleKeyframes.contains { abs($0.keyframe.speed - 1) > 0.001 }
    }

    private var minimumLength: Double { min(Self.minimumLength, duration) }

    func index(of id: UUID) -> Int? {
        segments.firstIndex { $0.id == id }
    }

    /// Moves a segment's start. Its sound moves with it, unless
    /// `keepingAudio` (the frames alone), where the sound's start stays put
    /// until the frames reach it.
    mutating func setStart(_ time: Double, of id: UUID, keepingAudio: Bool = false) {
        guard let index = index(of: id) else { return }
        let segment = segments[index]
        segments[index].start = min(max(time, segment.slotStart), segment.end - minimumLength)
        if keepingAudio {
            segments[index].audioLead = segment.audioStart - segments[index].start
        }
        segments[index].fitAudio()
    }

    mutating func setEnd(_ time: Double, of id: UUID, keepingAudio: Bool = false) {
        guard let index = index(of: id) else { return }
        let segment = segments[index]
        segments[index].end = max(min(time, segment.slotEnd), segment.start + minimumLength)
        if keepingAudio {
            segments[index].audioTail = segments[index].end - segment.audioEnd
        }
        segments[index].fitAudio()
    }

    /// Trims a segment's sound alone, within its frames.
    mutating func setAudioStart(_ time: Double, of id: UUID) {
        guard let index = index(of: id) else { return }
        segments[index].audioLead = time - segments[index].start
        segments[index].audioLead = min(max(segments[index].audioLead, 0), segments[index].length - segments[index].audioTail)
    }

    mutating func setAudioEnd(_ time: Double, of id: UUID) {
        guard let index = index(of: id) else { return }
        segments[index].audioTail = segments[index].end - time
        segments[index].audioTail = min(max(segments[index].audioTail, 0), segments[index].length - segments[index].audioLead)
    }

    /// Splits the segment kept around `time` in two there. Fails where
    /// either half would be shorter than the minimum.
    @discardableResult
    mutating func cut(at time: Double) -> Bool {
        guard let index = segments.firstIndex(where: {
            time - $0.start >= minimumLength && $0.end - time >= minimumLength
        }) else { return false }
        let segment = segments[index]
        // Each half keeps the part of the sound over its frames.
        var first = CaptureViewerVideoSegment(
            id: segment.id, slotStart: segment.slotStart, slotEnd: time, start: segment.start, end: time,
            speed: segment.speed, volume: segment.volume, fadesIn: segment.fadesIn, fadesOut: false,
            audioLead: segment.audioLead, audioTail: max(0, time - segment.audioEnd)
        )
        var second = CaptureViewerVideoSegment(
            id: UUID(), slotStart: time, slotEnd: segment.slotEnd, start: time, end: segment.end,
            speed: segment.speed, volume: segment.volume, fadesIn: false, fadesOut: segment.fadesOut,
            audioLead: max(0, segment.audioStart - time), audioTail: segment.audioTail
        )
        first.fitAudio()
        second.fitAudio()
        segments.replaceSubrange(index...index, with: [first, second])
        return true
    }

    /// Drops every segment's trimmed-off parts: each keeps only what is
    /// between its handles, and the segments share the track by that.
    /// Returns whether anything was trimmed off.
    @discardableResult
    mutating func applyTrims() -> Bool {
        var changed = false
        for index in segments.indices where segments[index].slotStart != segments[index].start
            || segments[index].slotEnd != segments[index].end {
            segments[index].slotStart = segments[index].start
            segments[index].slotEnd = segments[index].end
            changed = true
        }
        return changed
    }

    // MARK: Keyframes

    /// The keyframes in what is kept, with the segment each is in.
    var visibleKeyframes: [(keyframe: CaptureViewerVideoKeyframe, segment: Int)] {
        keyframes.compactMap { keyframe in
            segments.firstIndex { keyframe.time >= $0.start && keyframe.time <= $0.end }
                .map { (keyframe, $0) }
        }
    }

    /// Adds a keyframe at `time`, or removes the one already there. Returns
    /// the new keyframe's id, or `nil` if one was removed or `time` isn't kept.
    @discardableResult
    mutating func toggleKeyframe(at time: Double) -> UUID? {
        if let existing = visibleKeyframes.first(where: { abs($0.keyframe.time - time) <= Self.keyframeTolerance }) {
            removeKeyframe(existing.keyframe.id)
            return nil
        }
        return insertKeyframe(at: time)
    }

    /// A new keyframe takes the speed already playing there (before the
    /// segment's and the whole video's), and the way the one before it
    /// moves on, so adding one changes nothing by itself. One ahead of the
    /// others holds its 1× until the next.
    @discardableResult
    mutating func insertKeyframe(at time: Double) -> UUID? {
        guard segments.contains(where: { time >= $0.start && time <= $0.end }) else { return nil }
        let visible = visibleKeyframes.map(\.keyframe)
        let ramps = visible.last { $0.time <= time }?.ramps ?? visible.isEmpty
        let keyframe = CaptureViewerVideoKeyframe(
            id: UUID(),
            time: time,
            speed: keyframeSpeed(at: time),
            volume: keyframeVolume(at: time),
            ramps: ramps
        )
        keyframes.append(keyframe)
        keyframes.sort { $0.time < $1.time }
        return keyframe.id
    }

    mutating func removeKeyframe(_ id: UUID) {
        keyframes.removeAll { $0.id == id }
    }

    /// Moves a keyframe along the segment it is in, staying in what is kept.
    mutating func moveKeyframe(_ id: UUID, to time: Double) {
        guard let index = keyframes.firstIndex(where: { $0.id == id }),
              let segment = segments.first(where: { keyframes[index].time >= $0.start && keyframes[index].time <= $0.end })
        else { return }
        keyframes[index].time = min(max(time, segment.start), segment.end)
        keyframes.sort { $0.time < $1.time }
    }

    /// Where a time of the source lands in the saved video, if it is kept.
    func outputTime(of time: Double) -> Double? {
        guard segments.contains(where: { time >= $0.start && time <= $0.end }) else { return nil }
        var offset = 0.0
        for chunk in speedChunks {
            if time <= chunk.start { break }
            if time < chunk.end {
                return offset + chunk.outputLength * (time - chunk.start) / (chunk.end - chunk.start)
            }
            offset += chunk.outputLength
        }
        return offset
    }

    // MARK: Speed

    /// `speed` for one keyframe, one segment, or (with neither) the whole video.
    mutating func setSpeed(_ speed: Double, keyframe: UUID? = nil, segment: UUID? = nil) {
        let speed = min(max(speed, Self.speedRange.lowerBound), Self.speedRange.upperBound)
        if let keyframe {
            guard let index = keyframes.firstIndex(where: { $0.id == keyframe }) else { return }
            keyframes[index].speed = speed
        } else if let segment {
            guard let index = index(of: segment) else { return }
            segments[index].speed = speed
        } else {
            self.speed = speed
        }
    }

    mutating func setRamps(_ ramps: Bool, keyframe id: UUID) {
        guard let index = keyframes.firstIndex(where: { $0.id == id }) else { return }
        keyframes[index].ramps = ramps
    }

    // MARK: Volume

    /// `volume` (0 to 1) for one keyframe, one segment, or the whole video.
    mutating func setVolume(_ volume: Double, keyframe: UUID? = nil, segment: UUID? = nil) {
        let volume = min(max(volume, 0), 1)
        if let keyframe {
            guard let index = keyframes.firstIndex(where: { $0.id == keyframe }) else { return }
            keyframes[index].volume = volume
        } else if let segment {
            guard let index = index(of: segment) else { return }
            segments[index].volume = volume
        } else {
            self.volume = volume
        }
    }

    /// One sound track's own volume (0 to 1).
    mutating func setTrackVolume(_ volume: Double, track: Int) {
        guard trackVolumes.indices.contains(track) else { return }
        trackVolumes[track] = min(max(volume, 0), 1)
    }

    /// A track's own volume; full for a track it doesn't know.
    func trackVolume(_ track: Int) -> Double {
        trackVolumes.indices.contains(track) ? trackVolumes[track] : 1
    }

    // MARK: Added tracks

    /// The source's own sound tracks, which come first.
    var sourceTrackCount: Int { trackVolumes.count - addedTracks.count }

    /// The added track at `track` among all of them, if it is one.
    func addedTrack(at track: Int) -> CaptureViewerAddedTrack? {
        let index = track - sourceTrackCount
        return addedTracks.indices.contains(index) ? addedTracks[index] : nil
    }

    /// Lays in sound track `track` of `url`, `length` long, from `time` on,
    /// at full volume. Returns its id.
    @discardableResult
    mutating func addTrack(url: URL, track: Int, name: String, length: Double, at time: Double) -> UUID? {
        guard length > 0 else { return nil }
        let added = CaptureViewerAddedTrack(
            id: UUID(), url: url, track: track, name: name, offset: trackOffset(time), length: length, available: length
        )
        addedTracks.append(added)
        trackVolumes.append(1)
        fitDuration()
        return added.id
    }

    /// Moves an added track to start at `time`.
    mutating func moveTrack(_ id: UUID, to time: Double) {
        guard let index = addedTracks.firstIndex(where: { $0.id == id }) else { return }
        addedTracks[index].offset = trackOffset(time)
        fitDuration()
    }

    /// Moves an added track's start to `time`, its end holding: later
    /// trims its file's sound off, earlier brings it back, as far as the
    /// file's start (or the timeline's) at most.
    mutating func trimTrack(_ id: UUID, start time: Double) {
        guard let index = addedTracks.firstIndex(where: { $0.id == id }) else { return }
        let track = addedTracks[index]
        let shortest = min(Self.minimumLength, track.available)
        let earliest = max(0, track.offset - track.inset)
        let latest = max(earliest, min(track.end - shortest, duration - minimumLength))
        let start = min(max(time, earliest), latest)
        addedTracks[index].inset = track.inset + start - track.offset
        addedTracks[index].offset = start
        addedTracks[index].length = track.end - start
        fitDuration()
    }

    /// Moves an added track's end to `time`, as far as its file's sound
    /// runs (and, in a video, its end) at most.
    mutating func trimTrack(_ id: UUID, end time: Double) {
        guard let index = addedTracks.firstIndex(where: { $0.id == id }) else { return }
        let track = addedTracks[index]
        let shortest = min(Self.minimumLength, track.available)
        var latest = track.offset + track.available - track.inset
        if !growsWithAddedTracks { latest = min(latest, max(duration, track.offset + shortest)) }
        let end = max(min(time, latest), track.offset + shortest)
        addedTracks[index].length = end - track.offset
        fitDuration()
    }

    /// Takes an added track out; the source's own stay.
    mutating func removeTrack(_ id: UUID) {
        guard let index = addedTracks.firstIndex(where: { $0.id == id }) else { return }
        trackVolumes.remove(at: sourceTrackCount + index)
        addedTracks.remove(at: index)
        fitDuration()
    }

    /// Where a track can start: from the beginning to just before the end.
    private func trackOffset(_ time: Double) -> Double {
        min(max(time, 0), max(0, duration - minimumLength))
    }

    /// Where the stretch `start` to `end` of the source shows: a piece in
    /// each segment whose slot holds part of it, none elsewhere.
    func pieces(from start: Double, to end: Double) -> [CaptureViewerTrackPiece] {
        segments.enumerated().compactMap { index, segment in
            let from = max(start, segment.slotStart)
            let to = min(end, segment.slotEnd)
            guard to > from else { return nil }
            let holdsStart = start <= segment.audioStart + 0.000_001
            let holdsEnd = end >= segment.audioEnd - 0.000_001
            let lower = max(from, segment.audioStart)
            let upper = min(to, segment.audioEnd)
            let isKept = upper > lower || (holdsStart && holdsEnd && upper >= lower)
            return CaptureViewerTrackPiece(
                segment: index, from: from, to: to, kept: isKept ? lower...upper : nil,
                holdsStart: holdsStart, holdsEnd: holdsEnd
            )
        }
    }

    /// A sound track's pieces: the source's own run the whole timeline, one
    /// laid in just where it plays.
    func pieces(ofTrack track: Int) -> [CaptureViewerTrackPiece] {
        guard let added = addedTrack(at: track) else { return pieces(from: -.infinity, to: .infinity) }
        return pieces(from: added.offset, to: added.end)
    }

    /// How far in from its start sound `length` long is held, dragged in
    /// with the pointer at `time`: by its middle, or nearer its start where
    /// that would put the start before the timeline's.
    static func dropGrabOffset(length: Double, pointerAt time: Double) -> Double {
        min(max(0, length / 2), max(0, time))
    }

    /// Where sound held `grabOffset` in from its start would start with the
    /// pointer at `time`: wherever a track can.
    func dropStart(pointerAt time: Double, grabOffset: Double = 0) -> Double {
        trackOffset(time - grabOffset)
    }

    /// Sound alone runs as long as its longest track. Growing, the last
    /// segment's slot runs on to the new end (keeping it, if it kept the
    /// old end), or one is added there if the end was cut away; shrinking,
    /// segments past the new end go and the last one ends there.
    private mutating func fitDuration() {
        guard growsWithAddedTracks else { return }
        let target = max(sourceDuration, addedTracks.map(\.end).max() ?? 0)
        let old = duration
        guard abs(target - old) > 0.000_001 else { return }
        duration = target
        if target > old {
            guard let last = segments.indices.last else { return }
            if segments[last].slotEnd >= old - 0.000_001 {
                if segments[last].end >= old - 0.000_001 { segments[last].end = target }
                segments[last].slotEnd = target
            } else {
                segments.append(CaptureViewerVideoSegment(id: UUID(), slotStart: old, slotEnd: target, start: old, end: target))
            }
            return
        }
        while segments.count > 1, let last = segments.last, last.slotStart >= target - minimumLength {
            segments.removeLast()
        }
        guard let last = segments.indices.last, segments[last].slotEnd > target else { return }
        segments[last].slotEnd = target
        segments[last].end = min(segments[last].end, target)
        segments[last].start = max(segments[last].slotStart, min(segments[last].start, segments[last].end - minimumLength))
        segments[last].fitAudio()
    }

    mutating func setFades(in fadesIn: Bool? = nil, out fadesOut: Bool? = nil, segment id: UUID) {
        guard let index = index(of: id) else { return }
        if let fadesIn { segments[index].fadesIn = fadesIn }
        if let fadesOut { segments[index].fadesOut = fadesOut }
    }

    /// The keyframes' volume at `time`, like their speed but eased evenly;
    /// full before the first keyframe.
    func keyframeVolume(at time: Double) -> Double {
        let visible = visibleKeyframes.map(\.keyframe)
        guard let first = visible.first, let last = visible.last else { return 1 }
        if time < first.time { return 1 }
        if time >= last.time { return last.volume }
        guard let next = visible.firstIndex(where: { $0.time > time }) else { return last.volume }
        let from = visible[next - 1]
        let to = visible[next]
        guard from.ramps, to.time > from.time else { return from.volume }
        let progress = (time - from.time) / (to.time - from.time)
        return from.volume + (to.volume - from.volume) * progress * progress * (3 - 2 * progress)
    }

    /// The volume playing at `time`, in `segment` (by default, the one keeping it).
    func playbackVolume(at time: Double, segment id: UUID? = nil) -> Double {
        let segment = id.flatMap(index(of:)).map { segments[$0] }
            ?? segments.first { time >= $0.start && time < $0.end }
            ?? segments.last { time >= $0.start && time <= $0.end }
        // Silent outside the segment's sound; fades run from its edges.
        var fade = 1.0
        if let segment {
            if time < segment.audioStart || time > segment.audioEnd { return 0 }
            let length = min(Self.fadeLength, (segment.audioEnd - segment.audioStart) / 2)
            if segment.fadesIn, length > 0 { fade = min(fade, (time - segment.audioStart) / length) }
            if segment.fadesOut, length > 0 { fade = min(fade, (segment.audioEnd - time) / length) }
        }
        let product = volume * (segment?.volume ?? 1) * keyframeVolume(at: time) * min(max(fade, 0), 1)
        return min(max(product, 0), 1)
    }

    /// The keyframes' speed at `time`, before the whole video's: eased
    /// between keyframes that ramp, held otherwise. Only what is kept counts.
    func keyframeSpeed(at time: Double) -> Double {
        let visible = visibleKeyframes.map(\.keyframe)
        guard let first = visible.first, let last = visible.last else { return 1 }
        if time < first.time { return 1 }
        if time >= last.time { return last.speed }
        guard let next = visible.firstIndex(where: { $0.time > time }) else { return last.speed }
        let from = visible[next - 1]
        let to = visible[next]
        guard from.ramps, to.time > from.time else { return from.speed }
        let progress = (time - from.time) / (to.time - from.time)
        let eased = progress * progress * (3 - 2 * progress)
        // Ease in log space, so 1× to 4× passes 2× halfway, as it feels.
        return exp(log(from.speed) + (log(to.speed) - log(from.speed)) * eased)
    }

    /// The speed playing at `time`, in `segment` (by default, the one
    /// keeping it; segments can meet at a time).
    func playbackSpeed(at time: Double, segment id: UUID? = nil) -> Double {
        let segment = id.flatMap(index(of:)).map { segments[$0] }
            ?? segments.first { time >= $0.start && time < $0.end }
            ?? segments.last { time >= $0.start && time <= $0.end }
        let product = speed * (segment?.speed ?? 1) * keyframeSpeed(at: time)
        return min(max(product, Self.speedRange.lowerBound), Self.speedRange.upperBound)
    }

    /// Everything kept, in order, as stretches of steady speed: whole
    /// stretches where speed and volume hold, short steps where either
    /// ramps between keyframes. Fades change evenly, so they stay whole.
    var speedChunks: [CaptureViewerSpeedChunk] {
        let visible = visibleKeyframes.map(\.keyframe)
        var chunks: [CaptureViewerSpeedChunk] = []
        for segment in segments {
            let fade = min(Self.fadeLength, (segment.audioEnd - segment.audioStart) / 2)
            var marks = [segment.start, segment.end, segment.audioStart, segment.audioEnd]
                + visible.map(\.time).filter { $0 > segment.start && $0 < segment.end }
            if segment.fadesIn { marks.append(segment.audioStart + fade) }
            if segment.fadesOut { marks.append(segment.audioEnd - fade) }
            marks = Array(Set(marks)).sorted()
            for (from, to) in zip(marks, marks.dropFirst()) where to > from {
                let ramping = visible.last { $0.time <= from }.map { keyframe in
                    keyframe.ramps && visible.contains {
                        $0.time > keyframe.time
                            && (abs($0.speed - keyframe.speed) > 0.0001 || abs($0.volume - keyframe.volume) > 0.0001)
                    }
                } ?? false
                let steps = ramping ? max(1, Int(((to - from) / Self.rampStep).rounded(.up))) : 1
                for step in 0..<steps {
                    let start = from + (to - from) * Double(step) / Double(steps)
                    let end = from + (to - from) * Double(step + 1) / Double(steps)
                    let middle = playbackSpeed(at: (start + end) / 2, segment: segment.id)
                    // Just inside each end, so a chunk of silence before the
                    // sound starts stays silent throughout.
                    let inset = min(0.000_001, (end - start) / 4)
                    chunks.append(CaptureViewerSpeedChunk(
                        start: start,
                        end: end,
                        outputLength: (end - start) / middle,
                        volumeStart: playbackVolume(at: start + inset, segment: segment.id),
                        volumeEnd: playbackVolume(at: end - inset, segment: segment.id)
                    ))
                }
            }
        }
        return chunks
    }

    /// Once a save bakes the speeds into the video, keyframes return to 1×
    /// at their new times, and segments and the whole video to 1×.
    func keyframesAfterSaving() -> [Double] {
        keyframes.compactMap { outputTime(of: $0.time) }
    }

    // MARK: Crop

    /// Whether anything kept shows less than the whole frame.
    var isCropped: Bool {
        crop != CaptureViewerCropGeometry.full
            || visibleKeyframes.contains { $0.keyframe.crop.map { $0 != CaptureViewerCropGeometry.full } ?? false }
    }

    /// Whether any kept keyframe sets a crop of its own.
    var hasCropKeyframes: Bool {
        visibleKeyframes.contains { $0.keyframe.crop != nil }
    }

    /// The video's own crop. A new shape reshapes every keyframe's crop to
    /// it, about each one's middle.
    mutating func setCrop(_ rect: CGRect) {
        let reshapes = !CaptureViewerCropGeometry.hasSameShape(rect, crop)
        crop = rect
        guard reshapes else { return }
        for index in keyframes.indices {
            if let own = keyframes[index].crop {
                keyframes[index].crop = CaptureViewerCropGeometry.reshaped(own, like: rect)
            }
        }
    }

    /// A keyframe's own crop (in the video's shape), or `nil` for none.
    mutating func setCrop(_ rect: CGRect?, keyframe id: UUID) {
        guard let index = keyframes.firstIndex(where: { $0.id == id }) else { return }
        keyframes[index].crop = rect.map { CaptureViewerCropGeometry.reshaped($0, like: crop) }
    }

    /// The part of the frame shown at `time`: eased between keyframes that
    /// ramp (as speed is), held otherwise. Only what is kept counts.
    func crop(at time: Double) -> CGRect {
        let visible = visibleKeyframes.map(\.keyframe)
        guard let first = visible.first, time >= first.time, let last = visible.last else { return crop }
        guard let next = visible.firstIndex(where: { $0.time > time }) else { return last.crop ?? crop }
        let from = visible[next - 1]
        let to = visible[next]
        guard from.ramps, to.time > from.time else { return from.crop ?? crop }
        let progress = (time - from.time) / (to.time - from.time)
        let eased = progress * progress * (3 - 2 * progress)
        return CaptureViewerCropGeometry.interpolate(from.crop ?? crop, to.crop ?? crop, CGFloat(eased))
    }

    /// The saved video's size for a source `videoSize` pixels big: the
    /// video's own crop of it, in even pixels as encoders want.
    func renderSize(forVideoOfSize videoSize: CGSize) -> CGSize {
        func even(_ value: CGFloat) -> CGFloat { max(2, (value / 2).rounded() * 2) }
        return CGSize(width: even(crop.width * videoSize.width), height: even(crop.height * videoSize.height))
    }

    /// Deletes a segment; the last one can't go.
    @discardableResult
    mutating func remove(_ id: UUID) -> Bool {
        guard segments.count > 1, let index = index(of: id) else { return false }
        segments.remove(at: index)
        return true
    }

    /// The segment at `time`: the one keeping it, else the one owning it.
    func segmentIndex(at time: Double) -> Int? {
        segments.firstIndex { time >= $0.start && time <= $0.end }
            ?? segments.firstIndex { $0.slot.contains(time) }
    }

    /// `time` if it is kept, otherwise the next kept time (or the very
    /// end), for a playhead left in a part that was trimmed or deleted.
    func clamped(_ time: Double) -> Double {
        if segments.contains(where: { time >= $0.start && time <= $0.end }) { return time }
        if let next = segments.first(where: { $0.start > time }) { return next.start }
        return segments.last?.end ?? 0
    }

    /// "0:03.2": minutes, seconds and tenths, for handles and the playhead.
    static func timeText(_ time: Double) -> String {
        let tenths = Int((max(0, time) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }
}

/// Where segments sit along a track `width` wide. Each gets a share of the
/// width in proportion to its slot, with room for its handles either side
/// and a small gap before the next.
nonisolated struct CaptureViewerTimelineGeometry {
    static let segmentGap: CGFloat = 3

    let width: CGFloat
    let handleWidth: CGFloat
    let slots: [ClosedRange<Double>]
    /// Each slot's frames: where they start and how wide they are.
    let strips: [(minX: CGFloat, width: CGFloat)]

    init(width: CGFloat, handleWidth: CGFloat, slots: [ClosedRange<Double>]) {
        self.width = width
        self.handleWidth = handleWidth
        self.slots = slots
        let count = CGFloat(slots.count)
        let fixed = count * handleWidth * 2 + max(0, count - 1) * Self.segmentGap
        let available = max(0, width - fixed)
        let total = slots.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        var x: CGFloat = 0
        var strips: [(minX: CGFloat, width: CGFloat)] = []
        for slot in slots {
            let share = total > 0 ? CGFloat((slot.upperBound - slot.lowerBound) / total) : 0
            let stripWidth = available * share
            strips.append((x + handleWidth, stripWidth))
            x += handleWidth * 2 + stripWidth + Self.segmentGap
        }
        self.strips = strips
    }

    func x(for time: Double, in index: Int) -> CGFloat {
        guard slots.indices.contains(index) else { return 0 }
        let slot = slots[index]
        let length = slot.upperBound - slot.lowerBound
        let fraction = length > 0 ? min(max((time - slot.lowerBound) / length, 0), 1) : 0
        return strips[index].minX + CGFloat(fraction) * strips[index].width
    }

    func time(for x: CGFloat, in index: Int) -> Double {
        guard slots.indices.contains(index) else { return 0 }
        let slot = slots[index]
        let strip = strips[index]
        guard strip.width > 0 else { return slot.lowerBound }
        let fraction = Double(min(max((x - strip.minX) / strip.width, 0), 1))
        return slot.lowerBound + fraction * (slot.upperBound - slot.lowerBound)
    }

    /// Which end of a track laid in `x` grabs (`true` for its start),
    /// given where they show, each with how wide the piece of the track
    /// there is: within `reach` outside either, or inside up to a third of
    /// the piece, the middle left for moving it. The nearer end wins; on a
    /// clip too narrow to tell, the side of its middle.
    static func trackEdge(
        at x: CGFloat,
        start: (x: CGFloat, width: CGFloat)?,
        end: (x: CGFloat, width: CGFloat)?,
        reach: CGFloat
    ) -> Bool? {
        let nearStart = start.map { x >= $0.x - reach && x <= $0.x + min(reach, $0.width / 3) } ?? false
        let nearEnd = end.map { x <= $0.x + reach && x >= $0.x - min(reach, $0.width / 3) } ?? false
        guard let start, let end, nearStart, nearEnd else { return nearStart ? true : nearEnd ? false : nil }
        let toStart = abs(x - start.x)
        let toEnd = abs(x - end.x)
        return toStart == toEnd ? x < (start.x + end.x) / 2 : toStart < toEnd
    }

    /// The segment under `x`, counting its handles and half of each gap;
    /// past either end, the nearest.
    func segmentIndex(at x: CGFloat) -> Int? {
        guard !strips.isEmpty else { return nil }
        let reach = handleWidth + Self.segmentGap / 2
        return strips.firstIndex { x <= $0.minX + $0.width + reach } ?? strips.count - 1
    }
}
