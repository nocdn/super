//
//  CaptureViewerMarkupTiming.swift
//  snap
//
//  When markup drawn on a video shows, and how it moves. Each piece shows
//  for a stretch of the source video (so cuts, trims and speed changes
//  carry it along), fading in and out at its ends if asked. Keyframes pin
//  its pose (where it is, its size and its turn) at moments; between them
//  it eases from one pose to the next, and it holds the first and last
//  poses before and after them. Without keyframes it stays put.
//
//  Editing markup at a moment when it has keyframes sets its pose there,
//  adding a keyframe if none is close: move it somewhere else later on and
//  it glides there.
//

import CoreGraphics
import Foundation

/// The parts of markup that keyframes animate.
nonisolated struct CaptureViewerMarkupPose: Equatable, Sendable {
    var start: CGPoint
    var end: CGPoint
    var rotation: CGFloat
    var fontSize: CGFloat
    var headLength: CGFloat?
    var headHalfWidth: CGFloat?

    /// Eased from `from` to `to` as `progress` runs from 0 to 1.
    static func interpolate(_ from: Self, _ to: Self, _ progress: CGFloat) -> Self {
        let t = progress * progress * (3 - 2 * progress)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: mix(a.x, b.x), y: mix(a.y, b.y)) }
        func mix(_ a: CGFloat?, _ b: CGFloat?) -> CGFloat? {
            guard let a, let b else { return t < 0.5 ? a : b }
            return mix(a, b)
        }
        return Self(
            start: mix(from.start, to.start),
            end: mix(from.end, to.end),
            rotation: mix(from.rotation, to.rotation),
            fontSize: mix(from.fontSize, to.fontSize),
            headLength: mix(from.headLength, to.headLength),
            headHalfWidth: mix(from.headHalfWidth, to.headHalfWidth)
        )
    }
}

nonisolated struct CaptureViewerMarkupKeyframe: Equatable, Sendable {
    let id: UUID
    /// Seconds of the source video.
    var time: Double
    var pose: CaptureViewerMarkupPose
}

nonisolated struct CaptureViewerMarkupTiming: Equatable, Sendable {
    /// New markup shows for this long, or to the end of its segment.
    static let defaultLength: Double = 3
    static let minimumLength: Double = 0.2
    static let fadeLength: Double = 0.3
    /// A keyframe this close to a time counts as the one there.
    static let keyframeTolerance: Double = 0.05

    /// Seconds of the source video, `start` up to `end`.
    var start: Double
    var end: Double
    var fadesIn = false
    var fadesOut = false
    /// In time order.
    private(set) var keyframes: [CaptureViewerMarkupKeyframe] = []

    init(start: Double, end: Double) {
        self.start = start
        self.end = max(end, start)
    }

    var length: Double { end - start }

    func contains(_ time: Double) -> Bool {
        time >= start - 0.000_001 && time <= end + 0.000_001
    }

    /// 1 while fully shown, easing towards 0 at an end that fades.
    func opacity(at time: Double) -> CGFloat {
        guard contains(time) else { return 0 }
        let fade = min(Self.fadeLength, length / 2)
        guard fade > 0 else { return 1 }
        var opacity = 1.0
        if fadesIn { opacity = min(opacity, (time - start) / fade) }
        if fadesOut { opacity = min(opacity, (end - time) / fade) }
        return CGFloat(min(max(opacity, 0), 1))
    }

    /// The keyframes' pose at `time`, or `nil` without keyframes.
    func pose(at time: Double) -> CaptureViewerMarkupPose? {
        guard let first = keyframes.first, let last = keyframes.last else { return nil }
        if time <= first.time { return first.pose }
        guard let next = keyframes.firstIndex(where: { $0.time > time }) else { return last.pose }
        let from = keyframes[next - 1]
        let to = keyframes[next]
        let span = to.time - from.time
        return .interpolate(from.pose, to.pose, span > 0 ? CGFloat((time - from.time) / span) : 1)
    }

    func keyframe(near time: Double) -> CaptureViewerMarkupKeyframe? {
        keyframes
            .filter { abs($0.time - time) <= Self.keyframeTolerance }
            .min { abs($0.time - time) < abs($1.time - time) }
    }

    /// Pins `pose` at `time`: the keyframe there changes, or a new one is
    /// added. Returns its id.
    @discardableResult
    mutating func setPose(_ pose: CaptureViewerMarkupPose, at time: Double) -> UUID {
        if let existing = keyframe(near: time), let index = keyframes.firstIndex(where: { $0.id == existing.id }) {
            keyframes[index].pose = pose
            return existing.id
        }
        let keyframe = CaptureViewerMarkupKeyframe(id: UUID(), time: time, pose: pose)
        keyframes.append(keyframe)
        keyframes.sort { $0.time < $1.time }
        return keyframe.id
    }

    /// Removes the keyframe near `time`, or adds one there holding `pose`.
    /// Returns the added keyframe's id, or `nil` when one was removed.
    mutating func toggleKeyframe(at time: Double, pose: CaptureViewerMarkupPose) -> UUID? {
        if let existing = keyframe(near: time) {
            removeKeyframe(existing.id)
            return nil
        }
        return setPose(pose, at: time)
    }

    mutating func removeKeyframe(_ id: UUID) {
        keyframes.removeAll { $0.id == id }
    }

    /// Keyframes stay within what shows.
    mutating func moveKeyframe(_ id: UUID, to time: Double) {
        guard let index = keyframes.firstIndex(where: { $0.id == id }) else { return }
        keyframes[index].time = min(max(time, start), end)
        keyframes.sort { $0.time < $1.time }
    }

    /// Slides the whole stretch, keyframes and all, keeping it within the video.
    mutating func move(to newStart: Double, duration: Double) {
        let delta = min(max(newStart, 0), max(0, duration - length)) - start
        start += delta
        end += delta
        for index in keyframes.indices {
            keyframes[index].time += delta
        }
    }

    /// Trims the start, keeping it at least `minimumLength` before the end.
    mutating func setStart(_ time: Double) {
        start = min(max(time, 0), end - Self.minimumLength)
    }

    mutating func setEnd(_ time: Double, duration: Double) {
        end = max(min(time, duration), start + Self.minimumLength)
    }

    /// Moves every keyframe's pose by `delta` (unit coordinates).
    mutating func offsetPoses(by delta: CGPoint) {
        for index in keyframes.indices {
            keyframes[index].pose.start.x += delta.x
            keyframes[index].pose.start.y += delta.y
            keyframes[index].pose.end.x += delta.x
            keyframes[index].pose.end.y += delta.y
        }
    }

    /// A new text size applies to every keyframe too.
    mutating func setFontSize(_ size: CGFloat) {
        for index in keyframes.indices {
            keyframes[index].pose.fontSize = size
        }
    }
}

extension CaptureViewerMarkupTiming {
    /// Rows for markup bars, in the order given: each goes in the lowest
    /// row free when it starts, up to `maximum` rows; past that they share
    /// the last.
    static func rows(for timings: [CaptureViewerMarkupTiming], maximum: Int) -> [Int] {
        var rowEnds: [Double] = []
        var rows = [Int](repeating: 0, count: timings.count)
        for index in timings.indices.sorted(by: { timings[$0].start < timings[$1].start }) {
            let timing = timings[index]
            if let free = rowEnds.firstIndex(where: { $0 <= timing.start }) {
                rows[index] = free
                rowEnds[free] = timing.end
            } else if rowEnds.count < maximum {
                rows[index] = rowEnds.count
                rowEnds.append(timing.end)
            } else {
                rows[index] = maximum - 1
                rowEnds[maximum - 1] = max(rowEnds[maximum - 1], timing.end)
            }
        }
        return rows
    }
}

extension CaptureViewerAnnotation {
    var pose: CaptureViewerMarkupPose {
        get {
            CaptureViewerMarkupPose(
                start: start,
                end: end,
                rotation: rotation,
                fontSize: fontSize,
                headLength: headLength,
                headHalfWidth: headHalfWidth
            )
        }
        set {
            start = newValue.start
            end = newValue.end
            rotation = newValue.rotation
            fontSize = newValue.fontSize
            headLength = newValue.headLength
            headHalfWidth = newValue.headHalfWidth
        }
    }

    /// The same markup `delta` (unit coordinates) along, keyframes and all.
    func offset(by delta: CGPoint) -> CaptureViewerAnnotation {
        var moved = self
        moved.start = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
        moved.end = CGPoint(x: end.x + delta.x, y: end.y + delta.y)
        moved.timing?.offsetPoses(by: delta)
        return moved
    }

    /// How it looks at `time` (seconds of the source video), or `nil` when
    /// it doesn't show then. Markup without timing (on photos) always shows.
    func shown(at time: Double?) -> CaptureViewerAnnotation? {
        guard let timing, let time else { return self }
        guard timing.contains(time) else { return nil }
        var shown = self
        if let pose = timing.pose(at: time) { shown.pose = pose }
        shown.opacity = timing.opacity(at: time)
        return shown
    }

    /// This markup, edited so it shows as `shown` at `time`: the change is
    /// kept as it is, except that with keyframes its pose becomes a
    /// keyframe at `time`.
    func applying(shown: CaptureViewerAnnotation, at time: Double?) -> CaptureViewerAnnotation {
        var result = shown
        result.opacity = 1
        result.timing = timing
        guard var timing, let time, !timing.keyframes.isEmpty else { return result }
        result.pose = pose
        if shown.pose != timing.pose(at: time) {
            timing.setPose(shown.pose, at: time)
        }
        result.timing = timing
        return result
    }
}
