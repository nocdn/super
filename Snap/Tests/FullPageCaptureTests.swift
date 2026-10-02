import CoreGraphics
import Foundation

@main
enum FullPageCaptureTests {
    static func main() {
        // A page of varied rows, seen through a 2880×1600 viewport scrolled
        // ~1200 px at a time, as full-page capture takes it.
        let width = 2880, pageHeight = 8600, viewport = 1600
        let page = makePage(width: width, height: pageHeight)
        let offsets = [0, 1210, 2390, 3600, 4790, 6000, pageHeight - viewport]
        let strips = offsets.map { page.cropping(to: CGRect(x: 0, y: $0, width: width, height: viewport))! }

        let start = Date()
        let stitched = VerticalImageStitcher.stitch(strips, maxHeight: 20_000)!
        let seconds = Date().timeIntervalSince(start)

        precondition(stitched.width == width && stitched.height == pageHeight, "stitched \(stitched.width)×\(stitched.height)")
        precondition(rows(of: stitched) == rows(of: page), "stitched page differs from the original")
        // Was minutes on the main thread in Debug; keep it well clear of that.
        precondition(seconds < 8, "stitching took \(seconds)s")

        // Its corner preview: the top of the page, the viewport's shape, small.
        let view = CGRect(x: 0, y: 0, width: 1440, height: 800)
        precondition(PreviewThumbnail.topCrop(imageSize: CGSize(width: 2880, height: 8600), viewSize: view.size) == CGRect(x: 0, y: 0, width: 2880, height: 1600))
        precondition(PreviewThumbnail.topCrop(imageSize: CGSize(width: 2880, height: 1700), viewSize: view.size) == nil, "a normal capture isn't cropped")
        let thumbnail = PreviewThumbnail.topOfPage(stitched, viewedThrough: view)!
        precondition(thumbnail.width == PreviewThumbnail.maximumPixelWidth && thumbnail.height == 356)
        print(String(format: "Full page capture tests passed (%d strips in %.2fs)", strips.count, seconds))
    }

    /// Each row band a different colour, with columns of detail, so every
    /// overlap has one clear match.
    private static func makePage(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        var seed: UInt64 = 42
        func next() -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((seed >> 33) % 1000) / 1000
        }
        var y = 0
        while y < height {
            let band = 3 + Int(next() * 9)
            context.setFillColor(red: next(), green: next(), blue: next(), alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: width, height: band))
            var x = 0
            while x < width {
                context.setFillColor(red: next(), green: next(), blue: next(), alpha: 1)
                context.fill(CGRect(x: x, y: y, width: 40, height: band))
                x += 40 + Int(next() * 200)
            }
            y += band
        }
        return context.makeImage()!
    }

    /// Every pixel, top row first, in one fixed format.
    private static func rows(of image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}
