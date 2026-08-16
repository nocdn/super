//
//  RecordingFormatConversionService.swift
//  snap
//
//  Creates an alternate-format copy of a completed recording.
//

import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

nonisolated enum RecordingFormatConversionService {
    struct Outcome: Sendable {
        let originalURL: URL
        let convertedURL: URL
    }

    static func convertCopy(
        sourceURL: URL,
        to targetFormat: RecordingFormat,
        destinationFolder: URL,
        framesPerSecond: Int
    ) async throws -> Outcome {
        guard let sourceFormat = RecordingFormat(
            rawValue: sourceURL.pathExtension.lowercased()
        ) else {
            throw ConversionError.unsupportedSourceFormat
        }
        guard sourceFormat != targetFormat else {
            throw ConversionError.sameFormat
        }

        // Put the original in the configured recordings folder first. If it is
        // already there, MediaFileStore returns it unchanged.
        let originalURL = try MediaFileStore.copyRecording(
            sourceURL,
            to: destinationFolder
        )
        let convertedURL = try MediaFileStore.availableRecordingURL(
            beside: originalURL,
            pathExtension: targetFormat.rawValue
        )

        switch (sourceFormat, targetFormat) {
        case (.mp4, .gif):
            _ = try await GIFRecordingExporter.convert(
                mp4URL: originalURL,
                framesPerSecond: framesPerSecond,
                destinationURL: convertedURL
            )
        case (.gif, .mp4):
            _ = try await GIFToMovieRecordingExporter.convert(
                gifURL: originalURL,
                destinationURL: convertedURL,
                fileType: .mp4
            )
        default:
            throw ConversionError.unsupportedConversion
        }

        return Outcome(
            originalURL: originalURL,
            convertedURL: convertedURL
        )
    }

    enum ConversionError: LocalizedError {
        case unsupportedSourceFormat
        case sameFormat
        case unsupportedConversion

        var errorDescription: String? {
            switch self {
            case .unsupportedSourceFormat:
                return "The recording format is not supported"
            case .sameFormat:
                return "The recording is already in that format"
            case .unsupportedConversion:
                return "That recording conversion is not supported"
            }
        }
    }
}

nonisolated enum GIFToMovieRecordingExporter {
    static func convert(
        gifURL: URL,
        destinationURL: URL,
        fileType: AVFileType
    ) async throws -> URL {
        guard let source = CGImageSourceCreateWithURL(gifURL as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let firstFrame = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ExportError.invalidGIF
        }

        let frameCount = CGImageSourceGetCount(source)
        let width = evenDimension(firstFrame.width)
        let height = evenDimension(firstFrame.height)
        try? FileManager.default.removeItem(at: destinationURL)

        var didFinish = false
        defer {
            if !didFinish {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        let writer = try AVAssetWriter(
            outputURL: destinationURL,
            fileType: fileType
        )
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(2_000_000, width * height * 4),
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ] as [String: Any],
            ]
        )
        input.expectsMediaDataInRealTime = false

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        guard writer.canAdd(input) else {
            throw ExportError.cannotAddVideoInput
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw ExportError.cannotStartWriting(
                writer.error?.localizedDescription
            )
        }
        writer.startSession(atSourceTime: .zero)

        var elapsed = 0.0
        for index in 0..<frameCount {
            try Task.checkCancellation()
            while !input.isReadyForMoreMediaData {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil),
                  let pixelBuffer = makePixelBuffer(
                    image: frame,
                    width: width,
                    height: height,
                    pool: adaptor.pixelBufferPool
                  ) else {
                writer.cancelWriting()
                throw ExportError.cannotRenderFrame
            }
            let presentationTime = CMTime(
                seconds: elapsed,
                preferredTimescale: 600
            )
            guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                writer.cancelWriting()
                throw ExportError.cannotAppendFrame(
                    writer.error?.localizedDescription
                )
            }
            elapsed += frameDelay(source: source, index: index)
        }

        writer.endSession(
            atSourceTime: CMTime(
                seconds: max(elapsed, 0.1),
                preferredTimescale: 600
            )
        )
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw ExportError.finalizationFailed(
                writer.error?.localizedDescription
            )
        }

        didFinish = true
        return destinationURL
    }

    private static func evenDimension(_ value: Int) -> Int {
        let positive = max(2, value)
        return positive.isMultiple(of: 2) ? positive : positive + 1
    }

    private static func frameDelay(
        source: CGImageSource,
        index: Int
    ) -> TimeInterval {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(
            source,
            index,
            nil
        ) as? [CFString: Any],
              let gifProperties = properties[kCGImagePropertyGIFDictionary]
                as? [CFString: Any] else {
            return 0.1
        }
        let unclamped = gifProperties[kCGImagePropertyGIFUnclampedDelayTime]
            as? NSNumber
        let clamped = gifProperties[kCGImagePropertyGIFDelayTime] as? NSNumber
        let delay = unclamped?.doubleValue ?? clamped?.doubleValue ?? 0.1
        return delay > 0.001 ? delay : 0.1
    }

    private static func makePixelBuffer(
        image: CGImage,
        width: Int,
        height: Int,
        pool: CVPixelBufferPool?
    ) -> CVPixelBuffer? {
        var optionalBuffer: CVPixelBuffer?
        let status: CVReturn
        if let pool {
            status = CVPixelBufferPoolCreatePixelBuffer(
                nil,
                pool,
                &optionalBuffer
            )
        } else {
            status = CVPixelBufferCreate(
                nil,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                [
                    kCVPixelBufferCGImageCompatibilityKey: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                ] as CFDictionary,
                &optionalBuffer
            )
        }
        guard status == kCVReturnSuccess, let buffer = optionalBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }

        context.setFillColor(CGColor.black)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(
            image,
            in: CGRect(
                x: 0,
                y: height - image.height,
                width: image.width,
                height: image.height
            )
        )
        return buffer
    }

    enum ExportError: LocalizedError {
        case invalidGIF
        case cannotAddVideoInput
        case cannotStartWriting(String?)
        case cannotRenderFrame
        case cannotAppendFrame(String?)
        case finalizationFailed(String?)

        var errorDescription: String? {
            switch self {
            case .invalidGIF:
                return "The GIF recording is invalid"
            case .cannotAddVideoInput:
                return "Could not create the MP4 video track"
            case .cannotStartWriting(let detail):
                return detail ?? "Could not start writing the MP4"
            case .cannotRenderFrame:
                return "Could not render a GIF frame"
            case .cannotAppendFrame(let detail):
                return detail ?? "Could not write a GIF frame to the MP4"
            case .finalizationFailed(let detail):
                return detail ?? "Could not finish the MP4"
            }
        }
    }
}
