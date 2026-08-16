//
//  RecordedVideoPreviewService.swift
//  snap
//
//  Loads the final duration and first frame from a saved recording.
//

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

struct RecordedVideoPreview {
    let image: CGImage
    let duration: TimeInterval
}

@MainActor
enum RecordedVideoPreviewService {
    static func load(from url: URL) async throws -> RecordedVideoPreview {
        if url.pathExtension.lowercased() == RecordingFormat.gif.rawValue {
            return try loadGIF(from: url)
        }

        let asset = AVURLAsset(url: url)
        let assetDuration = try await asset.load(.duration)
        let duration = CMTimeGetSeconds(assetDuration)
        guard duration.isFinite, duration >= 0 else {
            throw PreviewError.invalidDuration
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let result = try await generator.image(
            at: .zero
        )
        return RecordedVideoPreview(image: result.image, duration: duration)
    }

    private static func loadGIF(from url: URL) throws -> RecordedVideoPreview {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw PreviewError.invalidGIF
        }

        let duration = (0..<CGImageSourceGetCount(source)).reduce(0.0) { total, index in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(
                source,
                index,
                nil
            ) as? [CFString: Any],
                  let gifProperties = properties[kCGImagePropertyGIFDictionary]
                    as? [CFString: Any] else {
                return total
            }
            let unclamped = gifProperties[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber
            let clamped = gifProperties[kCGImagePropertyGIFDelayTime] as? NSNumber
            return total + ((unclamped ?? clamped)?.doubleValue ?? 0)
        }
        return RecordedVideoPreview(image: image, duration: duration)
    }

    private enum PreviewError: LocalizedError {
        case invalidDuration
        case invalidGIF

        var errorDescription: String? {
            switch self {
            case .invalidDuration: return "The recording has an invalid duration"
            case .invalidGIF: return "The GIF recording is invalid"
            }
        }
    }
}
