//
//  CaptureViewerTrim.swift
//  snap
//
//  Video editing maths. An edit is a run of segments of the source video,
//  in order. Each segment owns a stretch of the source (its slot) and keeps
//  part of it, between its two trim handles. Cutting splits a segment in
//  two at a time; deleting removes one, and the rest close up. Keyframes
//  mark times of the source; those in parts cut away are kept but hidden,
//  so undoing brings them back. The timeline geometry maps times to where
//  they sit on the track.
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

    var length: Double { end - start }
    var slot: ClosedRange<Double> { slotStart...slotEnd }
}

nonisolated struct CaptureViewerVideoKeyframe: Equatable, Sendable {
    let id: UUID
    /// A time of the source video.
    var time: Double
}

nonisolated struct CaptureViewerVideoEdit: Equatable, Sendable {
    /// The shortest a segment can be, in seconds.
    static let minimumLength: Double = 0.2
    /// A keyframe this close to the playhead counts as on it.
    static let keyframeTolerance: Double = 0.05

    private(set) var duration: Double
    private(set) var segments: [CaptureViewerVideoSegment]
    /// In time order.
    private(set) var keyframes: [CaptureViewerVideoKeyframe] = []

    init(duration: Double) {
        self.duration = max(0, duration)
        segments = [CaptureViewerVideoSegment(
            id: UUID(),
            slotStart: 0,
            slotEnd: self.duration,
            start: 0,
            end: self.duration
        )]
    }

    /// How long the edited video runs.
    var length: Double { segments.reduce(0) { $0 + $1.length } }

    /// Whether saving would change anything.
    var isEdited: Bool {
        guard segments.count == 1, let only = segments.first else { return true }
        return only.start > 0.001 || only.end < duration - 0.001
    }

    private var minimumLength: Double { min(Self.minimumLength, duration) }

    func index(of id: UUID) -> Int? {
        segments.firstIndex { $0.id == id }
    }

    mutating func setStart(_ time: Double, of id: UUID) {
        guard let index = index(of: id) else { return }
        let segment = segments[index]
        segments[index].start = min(max(time, segment.slotStart), segment.end - minimumLength)
    }

    mutating func setEnd(_ time: Double, of id: UUID) {
        guard let index = index(of: id) else { return }
        let segment = segments[index]
        segments[index].end = max(min(time, segment.slotEnd), segment.start + minimumLength)
    }

    /// Splits the segment kept around `time` in two there. Fails where
    /// either half would be shorter than the minimum.
    @discardableResult
    mutating func cut(at time: Double) -> Bool {
        guard let index = segments.firstIndex(where: {
            time - $0.start >= minimumLength && $0.end - time >= minimumLength
        }) else { return false }
        let segment = segments[index]
        segments.replaceSubrange(index...index, with: [
            CaptureViewerVideoSegment(id: segment.id, slotStart: segment.slotStart, slotEnd: time, start: segment.start, end: time),
            CaptureViewerVideoSegment(id: UUID(), slotStart: time, slotEnd: segment.slotEnd, start: time, end: segment.end),
        ])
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

    @discardableResult
    mutating func insertKeyframe(at time: Double) -> UUID? {
        guard segments.contains(where: { time >= $0.start && time <= $0.end }) else { return nil }
        let keyframe = CaptureViewerVideoKeyframe(id: UUID(), time: time)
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
        var offset = 0.0
        for segment in segments {
            if time >= segment.start && time <= segment.end {
                return offset + time - segment.start
            }
            offset += segment.length
        }
        return nil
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

    /// The segment under `x`, counting its handles and half of each gap;
    /// past either end, the nearest.
    func segmentIndex(at x: CGFloat) -> Int? {
        guard !strips.isEmpty else { return nil }
        let reach = handleWidth + Self.segmentGap / 2
        return strips.firstIndex { x <= $0.minX + $0.width + reach } ?? strips.count - 1
    }
}
