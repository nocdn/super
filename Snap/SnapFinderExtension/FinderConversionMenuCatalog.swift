//
//  FinderConversionMenuCatalog.swift
//  SnapFinderExtension
//

import Foundation

nonisolated enum FinderConversionMenuCatalog {
    struct Configuration: Equatable, Sendable {
        let primaryTargets: [String]
        let audioTargets: [String]
        /// A one-click item beside Convert to (HEIC: Convert to JPEG).
        var directActionTitle: String? = nil
        var directActionTarget: String? = nil
        /// Custom… (its window sets video and sound quality only).
        var offersCustomConversion = true

        var includesAudioExtraction: Bool { !audioTargets.isEmpty }
        var allTargets: [String] { primaryTargets + audioTargets }
    }

    static let videoTargets = ["mp4", "mov", "m4v", "gif", "webm"]
    static let audioTargets = ["mp3", "wav", "m4a", "aac", "flac", "aiff"]
    /// AVIF, HEIC and the rest ImageIO writes; WebP and JPEG XL with
    /// Homebrew's cwebp and cjxl.
    static let imageTargets = ["jpg", "png", "heic", "avif", "webp", "jxl", "tiff"]
    static let conversionTargets = videoTargets + audioTargets + imageTargets

    /// Sentinel format value that opens the app's custom conversion window.
    static let customConversionFormat = "custom"

    private static let videoSourceExtensions: Set<String> = [
        "mp4", "mov", "m4v", "gif", "webm", "mkv", "avi",
    ]
    private static let audioSourceExtensions: Set<String> = [
        "mp3", "wav", "wave", "m4a", "aac", "flac", "aiff", "aif",
        "caf", "ogg", "oga", "opus", "wma",
    ]
    /// Photos macOS can read. (GIFs count as video: they're animations.)
    private static let imageSourceExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "bmp", "webp", "avif", "jxl",
    ]

    /// One name for formats with two spellings, so .jpeg isn't offered .jpg.
    private static func canonicalExtension(_ pathExtension: String) -> String {
        switch pathExtension {
        case "jpeg": return "jpg"
        case "tif": return "tiff"
        case "heif": return "heic"
        case let other: return other
        }
    }

    /// Photos, videos and sound the capture viewer can open and edit.
    /// (GIFs only play there, and other video containers and Ogg, Opus or
    /// WMA sound don't play at all.)
    private static let markupSourceExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "bmp", "webp", "avif", "jxl",
        "mp4", "mov", "m4v",
        "m4a", "mp3", "wav", "wave", "aac", "aiff", "aif", "caf", "flac",
    ]

    static func supportsMarkup(pathExtensions: [String]) -> Bool {
        !pathExtensions.isEmpty && pathExtensions.allSatisfy { markupSourceExtensions.contains($0.lowercased()) }
    }

    static func configuration(forPathExtensions pathExtensions: [String]) -> Configuration? {
        guard !pathExtensions.isEmpty else { return nil }

        let pathExtensions = pathExtensions.map { $0.lowercased() }
        if pathExtensions.allSatisfy({ imageSourceExtensions.contains($0) }) {
            let sourceFormats = Set(pathExtensions.map(canonicalExtension))
            let targets = imageTargets.filter { !sourceFormats.contains($0) }
            guard !targets.isEmpty else { return nil }
            let allHEIC = sourceFormats == ["heic"]
            return Configuration(
                primaryTargets: targets,
                audioTargets: [],
                directActionTitle: allHEIC ? "Convert to JPEG" : nil,
                directActionTarget: allHEIC ? "jpg" : nil,
                offersCustomConversion: false
            )
        }
        let sourceKinds = pathExtensions.compactMap { pathExtension -> MediaKind? in
            if videoSourceExtensions.contains(pathExtension) { return .video }
            if audioSourceExtensions.contains(pathExtension) { return .audio }
            return nil
        }
        guard sourceKinds.count == pathExtensions.count else { return nil }

        let sourceExtensions = Set(pathExtensions)
        let availableAudioTargets = audioTargets.filter {
            !sourceExtensions.contains($0)
        }
        if sourceKinds.allSatisfy({ $0 == .video }) {
            let availableVideoTargets = videoTargets.filter {
                !sourceExtensions.contains($0)
            }
            guard !availableVideoTargets.isEmpty || !availableAudioTargets.isEmpty else {
                return nil
            }
            return Configuration(
                primaryTargets: availableVideoTargets,
                audioTargets: availableAudioTargets
            )
        }

        guard !availableAudioTargets.isEmpty else { return nil }
        return Configuration(
            primaryTargets: availableAudioTargets,
            audioTargets: []
        )
    }

    private enum MediaKind {
        case video
        case audio
    }
}
