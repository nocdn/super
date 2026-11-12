import AVFoundation
import CoreImage
import Foundation

/// Image generation can reject a movie that AVPlayer and AVAssetReader can
/// decode (including recordings with unusual leading sample timing). Keep
/// frames available without transcoding or changing the user's file.
nonisolated enum VideoFrameService {
    static func image(from asset: AVURLAsset, at time: CMTime = .zero) async throws -> CGImage {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        do {
            return try await generator.image(at: time).image
        } catch {
            try Task.checkCancellation()
            SnapLog.warning(.capture, "video frame generator failed; source=\(asset.url.lastPathComponent); error=\((error as NSError).description); trying decoder")
            return try await decodedImages(from: asset, at: [time])[0]
        }
    }

    /// Ordered frames for a timeline. One decoder pass recovers missing
    /// thumbnails, rather than opening a decoder for every timeline cell.
    static func thumbnails(from asset: AVURLAsset, at times: [CMTime], tolerance: CMTime, maximumSize: CGSize) async -> [CGImage] {
        guard !times.isEmpty else { return [] }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = maximumSize
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var images = [CGImage?](repeating: nil, count: times.count)
        for await result in generator.images(for: times) {
            guard !Task.isCancelled else { return [] }
            if let index = times.firstIndex(of: result.requestedTime) {
                images[index] = try? result.image
            }
        }
        let missing = images.indices.filter { images[$0] == nil }
        if !missing.isEmpty, !Task.isCancelled {
            do {
                let recovered = try await decodedImages(from: asset, at: missing.map { times[$0] }, maximumSize: maximumSize)
                for (index, image) in zip(missing, recovered) { images[index] = image }
            } catch {
                SnapLog.warning(.capture, "video timeline frames unavailable; source=\(asset.url.lastPathComponent); error=\((error as NSError).description)")
            }
        }
        return images.compactMap { $0 }
    }

    /// Samples in presentation order, retaining the frame covering each
    /// requested time. Requests must be ascending and within the video.
    static func decodedImages(from asset: AVURLAsset, at times: [CMTime], maximumSize: CGSize = .zero) async throws -> [CGImage] {
        guard let firstTime = times.first else { return [] }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FrameError.noVideo
        }
        let transform = try await track.load(.preferredTransform)
        let decoding = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ])
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw FrameError.noFrame }
            reader.add(output)
            reader.timeRange = CMTimeRange(start: firstTime, duration: .positiveInfinity)
            guard reader.startReading() else { throw reader.error ?? FrameError.noFrame }
            defer { reader.cancelReading() }
            let context = CIContext(options: [.cacheIntermediates: false])
            var images: [CGImage] = []
            var previous: CMSampleBuffer?

            func render(_ sample: CMSampleBuffer) throws -> CGImage {
                guard let buffer = sample.imageBuffer else { throw FrameError.noFrame }
                // Track transforms use a top-left origin; Core Image uses
                // bottom-left. Flip before and after applying the transform.
                var image = CIImage(cvPixelBuffer: buffer)
                let flip = CGAffineTransform(scaleX: 1, y: -1)
                image = image.transformed(by: flip.concatenating(transform).concatenating(flip))
                let extent = image.extent
                image = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
                if maximumSize.width > 0, maximumSize.height > 0 {
                    let scale = min(1, maximumSize.width / extent.width, maximumSize.height / extent.height)
                    image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                }
                guard let rendered = context.createCGImage(image, from: image.extent) else { throw FrameError.noFrame }
                return rendered
            }

            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard sample.imageBuffer != nil else { continue }
                while images.count < times.count, sample.presentationTimeStamp > times[images.count] {
                    images.append(try render(previous ?? sample))
                }
                guard images.count < times.count else { return images }
                previous = sample
            }
            if reader.status == .failed { throw reader.error ?? FrameError.noFrame }
            guard let previous else { throw FrameError.noFrame }
            while images.count < times.count { images.append(try render(previous)) }
            return images
        }
        return try await withTaskCancellationHandler {
            try await decoding.value
        } onCancel: {
            decoding.cancel()
        }
    }

    private enum FrameError: LocalizedError {
        case noVideo, noFrame

        var errorDescription: String? {
            switch self {
            case .noVideo: return "This file has no video track."
            case .noFrame: return "No readable video frame was found in this file."
            }
        }
    }
}
