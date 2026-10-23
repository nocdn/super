//
//  CaptureViewerInfo.swift
//  snap
//
//  The quiet details line in the capture viewer's top bar, for example
//  "1920 × 1080 · 0:12 · 4.5 MB". Anything unknown is left out. The
//  format is the name's own extension, which can be changed to save the
//  capture in another (see savableExtensions).
//

import CoreGraphics
import Foundation

nonisolated enum CaptureViewerInfo {
    static let separator = "  ·  "

    static func details(
        pixelSize: CGSize?,
        duration: TimeInterval?,
        byteCount: Int64?
    ) -> String {
        var parts: [String] = []
        if let pixelSize, pixelSize.width > 0, pixelSize.height > 0 {
            parts.append("\(Int(pixelSize.width)) × \(Int(pixelSize.height))")
        }
        if let duration, duration.isFinite, duration > 0 {
            parts.append(durationText(duration))
        }
        if let byteCount, byteCount > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))
        }
        return parts.joined(separator: separator)
    }

    /// A typed name made fit for a file: trimmed, with no path separators
    /// or leading dot, and not too long. `nil` when nothing usable is left.
    static func fileStem(from typed: String) -> String? {
        var stem = typed
            .components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespaces)
        while stem.hasPrefix(".") { stem.removeFirst() }
        stem = String(stem.prefix(200)).trimmingCharacters(in: .whitespaces)
        return stem.isEmpty ? nil : stem
    }

    /// A typed file name as a usable stem (see fileStem) and extension;
    /// without an extension ("Trip", "Trip.", or "v2.0 notes", whose last
    /// part doesn't look like one) it keeps `currentExtension`.
    static func fileName(from typed: String, currentExtension: String) -> (stem: String, pathExtension: String)? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
        guard let range = PreviewSaveRequest.extensionRange(in: name as String) else {
            return fileStem(from: name as String).map { ($0, currentExtension) }
        }
        let typedExtension = name.substring(with: range)
        guard let stem = fileStem(from: name.substring(to: range.location - 1)) else { return nil }
        return (stem, typedExtension.isEmpty ? currentExtension : typedExtension)
    }

    /// "Trip.png", or just "Trip" for a file without an extension.
    static func fileName(stem: String, pathExtension: String) -> String {
        pathExtension.isEmpty ? stem : stem + "." + pathExtension
    }

    enum FileKind {
        case image, animatedImage, video, audio
    }

    /// Extensions the editor can save a capture as, besides its own:
    /// photos as anything ImageIO writes (`imageExtensions`), videos as
    /// what the player opens again or as a GIF, and sound as what Snap
    /// writes with any edits (.mp3 only with FFmpeg; see
    /// CaptureViewerSavePlan). GIFs stay GIFs.
    static func savableExtensions(for kind: FileKind, imageExtensions: Set<String>, convertsToMP3: Bool) -> Set<String> {
        switch kind {
        case .image: return imageExtensions
        case .animatedImage: return ["gif"]
        case .video: return ["mp4", "mov", "m4v", "gif"]
        case .audio: return Set(["m4a", "wav", "aiff", "aif", "aifc", "caf", "aac", "flac"] + (convertsToMP3 ? ["mp3"] : []))
        }
    }

    /// "0:05", "1:02", "1:02:03". Short clips round up so they never read 0:00.
    static func durationText(_ duration: TimeInterval) -> String {
        let seconds = max(1, Int(duration.rounded()))
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        let remainder = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, remainder)
            : String(format: "%d:%02d", minutes, remainder)
    }
}
