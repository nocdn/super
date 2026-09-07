//
//  RecordingFrameRate.swift
//  snap
//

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

    static func framesPerSecond(for requestedFramesPerSecond: Int) -> Int {
        min(max(1, requestedFramesPerSecond), maximumFramesPerSecond)
    }
}
