import AVFoundation
import CoreGraphics
import Foundation

// Keep these service tests independent of app preferences and UI.
nonisolated enum SnapLog {
    enum Category { case capture }
    static func warning(_ category: Category, _ message: String) {}
}
nonisolated enum RecordingFormat: String { case gif }

@main
private enum VideoFrameLoadingTests {
    static func main() async throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let duplicate = AVURLAsset(url: folder.appendingPathComponent("duplicate.mp4"))
        // Establish that this fixture exercises the actual failure, rather
        // than merely testing the ordinary image-generator path.
        let generator = AVAssetImageGenerator(asset: duplicate)
        do {
            _ = try await generator.image(at: .zero)
            preconditionFailure("Expected the duplicate-timestamp fixture to reject image generation")
        } catch {
            precondition((error as NSError).domain == AVFoundationErrorDomain)
        }
        try await checkRecoveredVideo(duplicate.url, width: 160, height: 90)

        for name in ["normal", "rotated"] {
            let asset = AVURLAsset(url: folder.appendingPathComponent(name + ".mp4"))
            let time = CMTime(value: 3, timescale: 30)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let reference = try await generator.image(at: time).image
            let decoded = try await VideoFrameService.decodedImages(from: asset, at: [time])[0]
            precondition(decoded.width == reference.width && decoded.height == reference.height)
            // Check actual pixels: applying a portrait transform in the wrong
            // coordinate system preserves dimensions but turns it upside down.
            let expected = pixels(reference)
            let actual = pixels(decoded)
            let error = zip(expected, actual).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) } / Double(actual.count)
            precondition(error < 5, "Decoded pixels differ for \(name): \(error)")
            let first = try await VideoFrameService.image(from: asset)
            precondition(first.width == reference.width && first.height == reference.height)
            print("Normal loading and decoder pixel comparison passed:", name)
        }
        for name in ["audio.m4a", "broken.mp4", "missing.mp4"] {
            do {
                _ = try await VideoFrameService.image(from: AVURLAsset(url: folder.appendingPathComponent(name)))
                preconditionFailure("Expected an error for \(name)")
            } catch { print("Unreadable video correctly rejected:", name) }
        }
        let cancelled = Task {
            try await VideoFrameService.decodedImages(from: duplicate, at: [.zero])
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            preconditionFailure("Expected cancellation")
        } catch is CancellationError {} catch { preconditionFailure("Unexpected cancellation error: \(error)") }

        // Optionally exercise the affected user's file in place, read-only.
        for path in CommandLine.arguments.dropFirst(2) {
            try await checkRecoveredVideo(URL(fileURLWithPath: path), width: 798, height: 462)
        }
        print("Video frame loading tests passed")
    }

    private static func checkRecoveredVideo(_ url: URL, width: Int, height: Int) async throws {
        let asset = AVURLAsset(url: url)
        let preview = try await RecordedVideoPreviewService.load(from: url)
        precondition(preview.image.width == width && preview.image.height == height)
        precondition(preview.duration > 0)
        let times = (0..<40).map {
            CMTime(seconds: preview.duration * (Double($0) + 0.5) / 40, preferredTimescale: 600)
        }
        let images = await VideoFrameService.thumbnails(
            from: asset, at: times, tolerance: CMTime(value: 1, timescale: 600),
            maximumSize: CGSize(width: 120, height: 120)
        )
        precondition(images.count == times.count)
        precondition(images.allSatisfy { $0.width <= 120 && $0.height <= 120 })
        let copied = try await VideoFrameService.image(from: asset, at: times[20])
        precondition(copied.width == width && copied.height == height)
        print("Poster, 40 timeline frames, and frame copying recovered:", url.lastPathComponent)
    }

    private static func pixels(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}
