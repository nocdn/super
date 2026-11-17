import CoreGraphics
import Foundation

@main
private enum DictateWindowGlowTests {
    private static let renderHeight = 200
    static func main() {
        convertsFramesAcrossDisplays()
        staysAtTheBottom()
        reactsToSpeech()
        print("Dictate window glow tests passed")
    }

    private static func convertsFramesAcrossDisplays() {
        let convert = DictateWindowGlowRenderer.appKitFrame
        precondition(convert(CGRect(x: 80, y: 60, width: 900, height: 600), 900)
            == CGRect(x: 80, y: 240, width: 900, height: 600))
        // A display to the left, and one above the primary display.
        precondition(convert(CGRect(x: -1200, y: 100, width: 1000, height: 700), 900)
            == CGRect(x: -1200, y: 100, width: 1000, height: 700))
        precondition(convert(CGRect(x: 0, y: -1000, width: 1000, height: 700), 900)
            == CGRect(x: 0, y: 1200, width: 1000, height: 700))
        precondition(DictateWindowGlowRenderer.stripHeight(windowHeight: 200) == 60)
        precondition(DictateWindowGlowRenderer.stripHeight(windowHeight: 1800) == 200)
    }

    private static func staysAtTheBottom() {
        let image = render(level: 1, time: 0)
        // Rendering must leave the top completely transparent, even at full
        // volume. The center's mist stays lower than the corner plumes.
        for x in 0..<800 {
            precondition(alpha(image, x: x, y: renderHeight - 1) == 0)
        }
        for y in 160..<renderHeight {
            precondition(alpha(image, x: 400, y: y) == 0)
        }
        precondition(alpha(image, x: 400, y: 1) > 0)
        precondition(alpha(image, x: 1, y: 25) > 0)
        // The drawing outside the rounded lower corner stays transparent.
        precondition(alpha(image, x: 0, y: 0) == 0)
    }

    private static func reactsToSpeech() {
        let quiet = render(level: 0, time: 0)
        let speaking = render(level: 1, time: 0)
        precondition(quiet != render(level: 0, time: 2), "The resting glow should already be flowing")
        precondition(opacity(speaking) > opacity(quiet) * 1.5)
        precondition(speaking != render(level: 1, time: 2), "The mist should roll over time")
        precondition(quiet == render(level: -1, time: 0))
        precondition(speaking == render(level: 2, time: 0))
    }

    private static func render(level: CGFloat, time: TimeInterval) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: 800 * renderHeight * 4)
        pixels.withUnsafeMutableBytes { storage in
            let context = CGContext(
                data: storage.baseAddress, width: 800, height: renderHeight,
                bitsPerComponent: 8, bytesPerRow: 800 * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            DictateWindowGlowRenderer.draw(
                in: context, size: CGSize(width: 800, height: renderHeight), level: level, time: time
            )
        }
        return pixels
    }

    private static func alpha(_ pixels: [UInt8], x: Int, y: Int) -> UInt8 {
        // Bitmap rows run top-to-bottom; the renderer uses AppKit's y-up.
        pixels[((renderHeight - 1 - y) * 800 + x) * 4 + 3]
    }

    private static func opacity(_ pixels: [UInt8]) -> Double {
        stride(from: 3, to: pixels.count, by: 4).reduce(0) { $0 + Double(pixels[$1]) }
    }
}
