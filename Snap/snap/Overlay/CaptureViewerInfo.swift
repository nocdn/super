//
//  CaptureViewerInfo.swift
//  snap
//
//  The quiet details line in the capture viewer's top bar, for example
//  "1920 × 1080 · 0:12 · MOV · 4.5 MB". Anything unknown is left out.
//

import CoreGraphics
import Foundation

nonisolated enum CaptureViewerInfo {
    static let separator = "  ·  "

    static func details(
        pixelSize: CGSize?,
        duration: TimeInterval?,
        format: String?,
        byteCount: Int64?
    ) -> String {
        var parts: [String] = []
        if let pixelSize, pixelSize.width > 0, pixelSize.height > 0 {
            parts.append("\(Int(pixelSize.width)) × \(Int(pixelSize.height))")
        }
        if let duration, duration.isFinite, duration > 0 {
            parts.append(durationText(duration))
        }
        if let format, !format.isEmpty {
            parts.append(format.uppercased())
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
