import AVFoundation
import CoreServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Resolves pixel dimensions for images and videos for the Finder context menu.
/// Marked `nonisolated` so menu building never blocks the MainActor on AV loads.
nonisolated enum FileDimensions {
    /// Returns a display string such as `2455 × 681`, or `nil` when unavailable.
    static func displayString(for url: URL) -> String? {
        guard let size = pixelSize(for: url), size.width > 0, size.height > 0 else {
            return nil
        }
        return "\(size.width) × \(size.height)"
    }

    static func pixelSize(for url: URL) -> (width: Int, height: Int)? {
        if let size = spotlightPixelSize(for: url) {
            return size
        }
        if let size = imageIOPixelSize(for: url) {
            return size
        }
        if let size = videoPixelSize(for: url) {
            return size
        }
        return nil
    }

    private static func spotlightPixelSize(for url: URL) -> (width: Int, height: Int)? {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else {
            return nil
        }

        let width = intValue(from: MDItemCopyAttribute(item, kMDItemPixelWidth))
        let height = intValue(from: MDItemCopyAttribute(item, kMDItemPixelHeight))
        guard let width, let height, width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    private static func imageIOPixelSize(for url: URL) -> (width: Int, height: Int)? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
            return nil
        }
        guard CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }

        let width = intValue(from: properties[kCGImagePropertyPixelWidth] as CFTypeRef?)
        let height = intValue(from: properties[kCGImagePropertyPixelHeight] as CFTypeRef?)
        guard let width, let height, width > 0, height > 0 else {
            return nil
        }
        return (width, height)
    }

    private static func videoPixelSize(for url: URL) -> (width: Int, height: Int)? {
        let type = UTType(filenameExtension: url.pathExtension)
        let looksLikeVideo = type?.conforms(to: .movie) == true
            || type?.conforms(to: .video) == true
            || isLikelyVideoExtension(url.pathExtension)
        guard looksLikeVideo else {
            return nil
        }

        let asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: false]
        )

        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var resolved: (width: Int, height: Int)?

        Task.detached(priority: .userInitiated) {
            defer { semaphore.signal() }
            do {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard let track = tracks.first else { return }
                let naturalSize = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let transformed = naturalSize.applying(transform)
                let width = Int(abs(transformed.width).rounded())
                let height = Int(abs(transformed.height).rounded())
                if width > 0, height > 0 {
                    resolved = (width, height)
                }
            } catch {
                // Leave resolved nil.
            }
        }

        // Context menus must return quickly.
        _ = semaphore.wait(timeout: .now() + 0.4)
        return resolved
    }

    private static func intValue(from value: CFTypeRef?) -> Int? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            return number.intValue
        }
        if CFGetTypeID(value) == CFNumberGetTypeID() {
            var intValue = 0
            if CFNumberGetValue((value as! CFNumber), .intType, &intValue) {
                return intValue
            }
        }
        return nil
    }

    private static func isLikelyVideoExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return [
            "mp4", "mov", "m4v", "avi", "mkv", "mts", "m2ts", "mpg", "mpeg",
            "webm", "3gp", "wmv",
        ].contains(lower)
    }
}
