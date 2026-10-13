//
//  FinderConversionMenuCatalog.swift
//  SnapFinderExtension
//

import Foundation

nonisolated enum FinderConversionMenuCatalog {
    struct Configuration: Equatable, Sendable {
        let primaryTargets: [String]
        let audioTargets: [String]
        var directActionTitle: String? = nil

        var includesAudioExtraction: Bool { !audioTargets.isEmpty }
        var allTargets: [String] { primaryTargets + audioTargets }
    }

    static let videoTargets = ["mp4", "mov", "m4v", "gif", "webm"]
    static let audioTargets = ["mp3", "wav", "m4a", "aac", "flac", "aiff"]
    static let conversionTargets = videoTargets + audioTargets + ["jpg"]

    /// Sentinel format value that opens the app's custom conversion window.
    static let customConversionFormat = "custom"

    private static let videoSourceExtensions: Set<String> = [
        "mp4", "mov", "m4v", "gif", "webm", "mkv", "avi",
    ]
    private static let audioSourceExtensions: Set<String> = [
        "mp3", "wav", "wave", "m4a", "aac", "flac", "aiff", "aif",
        "caf", "ogg", "oga", "opus", "wma",
    ]

    /// Photos, videos and sound the capture viewer can open and edit.
    /// (GIFs only play there, and other video containers and Ogg, Opus or
    /// WMA sound don't play at all.)
    private static let markupSourceExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "bmp", "webp",
        "mp4", "mov", "m4v",
        "m4a", "mp3", "wav", "wave", "aac", "aiff", "aif", "caf", "flac",
    ]

    static func supportsMarkup(pathExtensions: [String]) -> Bool {
        !pathExtensions.isEmpty && pathExtensions.allSatisfy { markupSourceExtensions.contains($0.lowercased()) }
    }

    static func configuration(forPathExtensions pathExtensions: [String]) -> Configuration? {
        guard !pathExtensions.isEmpty else { return nil }

        let pathExtensions = pathExtensions.map { $0.lowercased() }
        if pathExtensions.allSatisfy({ $0 == "heic" }) {
            return Configuration(
                primaryTargets: ["jpg"],
                audioTargets: [],
                directActionTitle: "Convert to JPEG"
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
