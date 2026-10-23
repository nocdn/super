//
//  GIFRecordingExporter.swift
//  snap
//
//  Converts the finalized native video capture into an animated GIF:
//  at 50 FPS unless asked otherwise, Retina-size captures at half size.
//  A frame shown for several steps in a row (a 30 FPS video sampled at 50)
//  is written once, held for them all; delays are whole hundredths of a
//  second from the running total, so the GIF lasts as long as the video.
//

import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum GIFRecordingExporter {
    static func convert(
        mp4URL: URL,
        framesPerSecond: Int = GIFFrameRatePolicy.defaultFramesPerSecond,
        destinationURL: URL? = nil,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let asset = AVURLAsset(url: mp4URL)
        let assetDuration = try await asset.load(.duration)
        let duration = CMTimeGetSeconds(assetDuration)
        guard duration.isFinite, duration > 0 else {
            throw ExportError.invalidDuration
        }

        let fps = GIFFrameRatePolicy.framesPerSecond(for: framesPerSecond)
        let frameCount = max(1, Int(ceil(duration * Double(fps))))
        var outputSize: CGSize?
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let natural = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let turned = CGRect(origin: .zero, size: natural).applying(transform)
            let size = CGSize(width: abs(turned.width), height: abs(turned.height))
            let output = GIFFrameRatePolicy.outputSize(for: size)
            if output != size { outputSize = output }
        }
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

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if let outputSize {
            generator.maximumSize = outputSize
        }

        // Step `index` starts this many hundredths of a second in.
        func hundredths(_ index: Int) -> Int {
            Int((Double(index) * 100 / Double(fps)).rounded())
        }
        var pending: (image: CGImage, time: CMTime, firstIndex: Int)?
        func writePending(until endIndex: Int) {
            guard let pending else { return }
            let delay = Double(hundredths(endIndex) - hundredths(pending.firstIndex)) / 100
            let properties = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delay,
                    kCGImagePropertyGIFUnclampedDelayTime: delay,
                ],
            ] as CFDictionary
            CGImageDestinationAddImage(destination, pending.image, properties)
        }

        for index in 0..<frameCount {
            try Task.checkCancellation()
            let seconds = min(
                Double(index) / Double(fps),
                max(0, duration - 0.001)
            )
            let result = try await generator.image(
                at: CMTime(seconds: seconds, preferredTimescale: 600)
            )
            progress?(Double(index + 1) / Double(frameCount))
            // The same video frame again: the one waiting is held longer.
            if let waiting = pending, waiting.time == result.actualTime { continue }
            writePending(until: index)
            pending = (result.image, result.actualTime, index)
        }
        writePending(until: frameCount)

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
