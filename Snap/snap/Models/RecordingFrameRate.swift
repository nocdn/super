//
//  RecordingFrameRate.swift
//  snap
//

import CoreMedia
import Foundation

nonisolated enum RecordingFrameRate: Int, CaseIterable, Identifiable, Sendable {
    case fps15 = 15
    case fps24 = 24
    case fps30 = 30
    case fps60 = 60
    case fps120 = 120

    static let defaultValue: Self = .fps60

    var id: Int { rawValue }
    var displayName: String { "\(rawValue) FPS" }
}

nonisolated enum GIFFrameRatePolicy {
    /// GIF delays use hundredths of a second, so 50 FPS is the fastest
    /// broadly compatible rate that preserves playback duration.
    static let maximumFramesPerSecond = 50
    /// Snap's GIFs: 0.02 s a frame, a whole number of hundredths, so they
    /// play at exactly the speed recorded.
    static let defaultFramesPerSecond = maximumFramesPerSecond
    /// Longer than this (in pixels) and a GIF is made at half size: a
    /// Retina capture comes out at 1x, small enough for viewers to keep up.
    static let halvingThreshold: CGFloat = 1600

    static func framesPerSecond(for requestedFramesPerSecond: Int) -> Int {
        min(max(1, requestedFramesPerSecond), maximumFramesPerSecond)
    }

    static func outputSize(for size: CGSize) -> CGSize {
        guard max(size.width, size.height) > halvingThreshold else { return size }
        return CGSize(width: (size.width / 2).rounded(), height: (size.height / 2).rounded())
    }
}

nonisolated struct RecordingFrameTimeline: Sendable {
    private let framesPerSecond: CMTimeScale
    private var anchor: CMTime?
    private var lastFrameIndex: Int64 = -1

    init(framesPerSecond: Int) {
        self.framesPerSecond = CMTimeScale(max(1, framesPerSecond))
    }

    mutating func presentationTime(for sourceTime: CMTime) -> CMTime? {
        guard sourceTime.isNumeric else { return nil }
        guard let anchor else {
            self.anchor = sourceTime
            lastFrameIndex = 0
            return sourceTime
        }

        let elapsed = CMTimeSubtract(sourceTime, anchor)
        guard elapsed.isNumeric, CMTimeCompare(elapsed, .zero) >= 0 else { return nil }

        // ScreenCaptureKit timestamps follow the display clock and can land half a
        // frame apart. Bucket them onto the requested grid so 60 FPS stays capped
        // at 60 instead of producing a variable-rate track advertised as 120 FPS.
        let quarterFrameScale = framesPerSecond * 4
        let quarterFrames = CMTimeConvertScale(
            elapsed,
            timescale: quarterFrameScale,
            method: .roundTowardZero
        ).value
        let frameIndex = (quarterFrames + 1) / 4
        guard frameIndex > lastFrameIndex else { return nil }

        lastFrameIndex = frameIndex
        return CMTimeAdd(
            anchor,
            CMTime(value: frameIndex, timescale: framesPerSecond)
        )
    }
}
