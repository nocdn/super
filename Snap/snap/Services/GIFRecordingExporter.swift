//
//  GIFRecordingExporter.swift
//  snap
//
//  Converts the finalized native video capture into an animated GIF.
//

import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum GIFRecordingExporter {
    static func convert(
        mp4URL: URL,
        framesPerSecond: Int,
        destinationURL: URL? = nil
    ) async throws -> URL {
        let asset = AVURLAsset(url: mp4URL)
        let assetDuration = try await asset.load(.duration)
        let duration = CMTimeGetSeconds(assetDuration)
        guard duration.isFinite, duration > 0 else {
            throw ExportError.invalidDuration
        }

        let fps = GIFFrameRatePolicy.framesPerSecond(for: framesPerSecond)
        let frameCount = max(1, Int(ceil(duration * Double(fps))))
        let gifURL = destinationURL
            ?? mp4URL.deletingPathExtension().appendingPathExtension("gif")
        try? FileManager.default.removeItem(at: gifURL)
        var didFinish = false
        defer {
            if !didFinish {
                try? FileManager.default.removeItem(at: gifURL)
            }
        }

        guard let destination = CGImageDestinationCreateWithURL(
            gifURL as CFURL,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw ExportError.cannotCreateDestination
        }

        let gifProperties: [CFString: Any] = [
            kCGImagePropertyGIFLoopCount: 0,
        ]
        CGImageDestinationSetProperties(
            destination,
            [kCGImagePropertyGIFDictionary: gifProperties] as CFDictionary
        )

        let frameDelay = 1.0 / Double(fps)
        let frameGIFProperties: [CFString: Any] = [
            kCGImagePropertyGIFDelayTime: frameDelay,
            kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
        ]
        let frameProperties = [
            kCGImagePropertyGIFDictionary: frameGIFProperties,
        ] as CFDictionary

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        for index in 0..<frameCount {
            try Task.checkCancellation()
            let seconds = min(
                Double(index) / Double(fps),
                max(0, duration - 0.001)
            )
            let result = try await generator.image(
                at: CMTime(seconds: seconds, preferredTimescale: 600)
            )
            CGImageDestinationAddImage(destination, result.image, frameProperties)
        }

        guard CGImageDestinationFinalize(destination) else {
            throw ExportError.finalizationFailed
        }
        didFinish = true
        return gifURL
    }

    enum ExportError: LocalizedError {
        case invalidDuration
        case cannotCreateDestination
        case finalizationFailed

        var errorDescription: String? {
            switch self {
            case .invalidDuration: return "The recording has an invalid duration"
            case .cannotCreateDestination: return "Could not create the GIF file"
            case .finalizationFailed: return "Could not finish the GIF file"
            }
        }
    }
}
