//
//  FinderConversionOptions.swift
//  snap
//
//  User-tunable settings for custom Finder conversions.
//

import Foundation

nonisolated struct FinderConversionOptions: Equatable, Sendable {
    static let defaultQuality = 70
    static let minimumGIFFramesPerSecond = 5
    static let maximumGIFFramesPerSecond = 50

    /// 0…100; higher keeps more detail and makes larger files.
    var quality: Int

    /// Frame sampling rate for GIF output.
    var framesPerSecond: Int

    /// Output height cap for video targets; `nil` keeps the source resolution.
    var maxHeight: Int?

    init(
        quality: Int = Self.defaultQuality,
        framesPerSecond: Int = FinderGIFConversionSettings.defaultFramesPerSecond,
        maxHeight: Int? = nil
    ) {
        self.quality = min(100, max(0, quality))
        self.framesPerSecond = min(
            Self.maximumGIFFramesPerSecond,
            max(Self.minimumGIFFramesPerSecond, framesPerSecond)
        )
        self.maxHeight = maxHeight.map { max(2, min($0, 8192)) }
    }

    /// VideoToolbox average bitrate (kbps), 2–20 Mbps across the quality range.
    var videoBitrateKbps: Int {
        let fraction = Double(quality) / 100
        let megabits = 2.0 + 18.0 * fraction * fraction
        return Int((megabits * 10).rounded()) * 100
    }

    /// VP9 constant rate factor; lower keeps more detail (10 best, 63 worst).
    var webmConstantRateFactor: Int {
        max(10, 63 - Int((Double(quality) * 53 / 100).rounded()))
    }

    /// LAME quality scale for MP3 (0 best, 9 worst).
    var mp3Quality: Int {
        max(0, 9 - Int((Double(quality) * 9 / 100).rounded()))
    }

    /// AAC/Opus bitrate (kbps), snapped to 32 kbps steps from 96 to 320.
    var audioBitrateKbps: Int {
        let kbps = 96.0 + Double(quality) * 224.0 / 100.0
        return max(96, min(320, Int((kbps / 32).rounded()) * 32))
    }

    /// GIF palette size as a power of two from 4 to 256 colors.
    var gifMaxColors: Int {
        let linear = max(4.0, min(256.0, (Double(quality) * 256 / 100).rounded()))
        let exponent = Int(log2(linear).rounded())
        return min(256, max(4, 1 << exponent))
    }

    /// FFmpeg scale filter that caps output height without upscaling, or
    /// `nil` to keep the source resolution untouched.
    var scaleFilter: String? {
        guard let maxHeight, maxHeight > 0 else { return nil }
        return "scale=-2:min(trunc(ih/2)*2\\,\(maxHeight)):flags=lanczos"
    }
}

/// Output resolution presets offered by the custom conversion window.
/// Ordered small → large with `original` last so it sits at the slider maximum.
nonisolated enum FinderConversionResolution: Int, CaseIterable, Sendable {
    case p480
    case p720
    case p1080
    case p1440
    case p2160
    case original

    var maxHeight: Int? {
        switch self {
        case .p480: return 480
        case .p720: return 720
        case .p1080: return 1080
        case .p1440: return 1440
        case .p2160: return 2160
        case .original: return nil
        }
    }

    var displayName: String {
        switch self {
        case .p480: return "480p"
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .p1440: return "2K"
        case .p2160: return "4K"
        case .original: return "Original"
        }
    }
}
