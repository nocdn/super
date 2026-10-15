import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
private enum FinderImageConversionTests {
    private static let width = 2048
    private static let height = 1024
    private static let red: RGB = (255, 0, 0)
    private static let green: RGB = (0, 255, 0)
    private static let blue: RGB = (0, 0, 255)
    private static let yellow: RGB = (255, 255, 0)
    private typealias RGB = (UInt8, UInt8, UInt8)

    static func main() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("snap-heic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let image = makeImage(width, height) { ctx, w, h in
            fill(ctx, 0, h / 2, w / 2, h / 2, 1, 0, 0)
            fill(ctx, w / 2, h / 2, w / 2, h / 2, 0, 1, 0)
            fill(ctx, 0, 0, w / 2, h / 2, 0, 0, 1)
            fill(ctx, w / 2, 0, w / 2, h / 2, 1, 1, 0)
        }
        try convert(image, 6, root, height, width, blue, red, yellow, green)
        try convert(image, 2, root, width, height, green, red, yellow, blue)
        try preserveExisting(root)
        try reject(root, "corrupt", Data([0x00, 0x01, 0xFF, 0xD8]))
        try rejectRenamedJPEG(root)
        try flattenAlpha(root)
        try convertToOtherFormats(image, root)
        print("Finder image conversion tests passed")
    }

    /// AVIF through ImageIO and JPEG XL through cjxl (when installed): turned
    /// upright, and none of the fixture's private metadata carried over.
    private static func convertToOtherFormats(_ image: CGImage, _ root: URL) throws {
        let sourceURL = root.appendingPathComponent("other.heic")
        try writeHEIC(image, sourceURL, 6)
        var targets: [FinderImageConversionService.Target] = [.avif]
        if FinderImageConversionService.Tool.cjxl.url != nil {
            targets.append(.jxl)
        } else {
            print("cjxl not installed; skipping JPEG XL")
        }
        for target in targets {
            let destinationURL = root.appendingPathComponent("other.\(target.rawValue)")
            try FinderImageConversionService.convert(sourceURL: sourceURL, to: target, destinationURL: destinationURL)
            let converted = properties(destinationURL)
            let orientation = converted[kCGImagePropertyOrientation as String] as? Int
            check(orientation == nil || orientation == 1, "\(target) orientation not baked in")
            check(converted[kCGImagePropertyGPSDictionary as String] == nil, "\(target) GPS leaked")
            let exif = converted[kCGImagePropertyExifDictionary as String] as? [String: Any]
            check(exif?[kCGImagePropertyExifUserComment as String] == nil, "\(target) EXIF leaked")
            assertQuadrants(decode(destinationURL), height, width, blue, red, yellow, green)
            assertClean(root, missing: nil)
        }
    }

    private static func convert(
        _ image: CGImage, _ orientation: Int, _ root: URL,
        _ outW: Int, _ outH: Int, _ tl: RGB, _ tr: RGB, _ bl: RGB, _ br: RGB
    ) throws {
        let sourceURL = root.appendingPathComponent("ori-\(orientation).heic")
        let destinationURL = root.appendingPathComponent("ori-\(orientation).jpg")
        try writeHEIC(image, sourceURL, orientation)

        let source = properties(sourceURL)
        check(type(sourceURL) == "public.heic", "fixture is not HEIC")
        check(source[kCGImagePropertyPixelWidth as String] as? Int == width, "native width")
        check(source[kCGImagePropertyPixelHeight as String] as? Int == height, "native height")
        check(source[kCGImagePropertyOrientation as String] as? Int == orientation, "missing orientation \(orientation)")
        check(source[kCGImagePropertyGPSDictionary as String] != nil, "fixture missing GPS")
        let exif = source[kCGImagePropertyExifDictionary as String] as? [String: Any]
        check(exif?[kCGImagePropertyExifUserComment as String] as? String == "secret", "fixture missing EXIF")
        let iptc = source[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
        check(iptc?[kCGImagePropertyIPTCObjectName as String] as? String == "secret", "fixture missing IPTC")
        let tiff = source[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        check(tiff?[kCGImagePropertyTIFFModel as String] as? String == "Private Camera", "fixture missing TIFF")
        assertQuadrants(decode(sourceURL), width, height, red, green, blue, yellow)

        let original = try Data(contentsOf: sourceURL)
        try FinderImageConversionService.convertHEICToJPEG(sourceURL: sourceURL, destinationURL: destinationURL)
        check(try Data(contentsOf: sourceURL) == original, "source changed")
        check(type(destinationURL) == UTType.jpeg.identifier, "output is not JPEG")

        let jpegProps = properties(destinationURL)
        let jpegOrientation = jpegProps[kCGImagePropertyOrientation as String] as? Int
        check(jpegOrientation == nil || jpegOrientation == 1, "orientation not baked in")
        check(jpegProps[kCGImagePropertyGPSDictionary as String] == nil, "GPS leaked")
        check(jpegProps[kCGImagePropertyIPTCDictionary as String] == nil, "IPTC leaked")
        check(jpegProps[kCGImagePropertyExifDictionary as String] == nil, "EXIF leaked: \(jpegProps)")
        check(jpegProps[kCGImagePropertyTIFFDictionary as String] == nil, "TIFF leaked")

        let jpeg = decode(destinationURL)
        check(jpeg.width == outW && jpeg.height == outH, "size \(jpeg.width)x\(jpeg.height), expected \(outW)x\(outH)")
        assertQuadrants(jpeg, outW, outH, tl, tr, bl, br)
        assertClean(root, missing: nil)
    }

    private static func preserveExisting(_ root: URL) throws {
        let sourceURL = root.appendingPathComponent("ori-6.heic")
        let destinationURL = root.appendingPathComponent("existing.jpg")
        let original = try Data(contentsOf: sourceURL)
        let marker = Data("keep-me".utf8)
        try marker.write(to: destinationURL)
        do {
            try FinderImageConversionService.convertHEICToJPEG(sourceURL: sourceURL, destinationURL: destinationURL)
            fatalError("overwrite should fail")
        } catch FinderImageConversionService.ConversionError.destinationExists {
            check(try Data(contentsOf: destinationURL) == marker, "destination changed")
            check(try Data(contentsOf: sourceURL) == original, "source changed")
            assertClean(root, missing: nil)
        }
    }

    private static func reject(_ root: URL, _ name: String, _ data: Data) throws {
        let sourceURL = root.appendingPathComponent("\(name).heic")
        let destinationURL = root.appendingPathComponent("\(name).jpg")
        try data.write(to: sourceURL)
        do {
            try FinderImageConversionService.convertHEICToJPEG(sourceURL: sourceURL, destinationURL: destinationURL)
            fatalError("\(name) should fail")
        } catch is FinderImageConversionService.ConversionError {
            assertClean(root, missing: destinationURL)
        }
    }

    private static func rejectRenamedJPEG(_ root: URL) throws {
        let jpegURL = root.appendingPathComponent("plain.jpeg")
        let disguised = root.appendingPathComponent("plain.heic")
        try write(makeImage(8, 8) { ctx, w, h in fill(ctx, 0, 0, w, h, 1, 0, 0) }, jpegURL, .jpeg)
        try FileManager.default.copyItem(at: jpegURL, to: disguised)
        check(type(disguised) == UTType.jpeg.identifier, "renamed JPEG still JPEG")
        let destinationURL = root.appendingPathComponent("plain.jpg")
        do {
            try FinderImageConversionService.convertHEICToJPEG(sourceURL: disguised, destinationURL: destinationURL)
            fatalError("renamed JPEG should fail")
        } catch FinderImageConversionService.ConversionError.unsupportedSourceFormat {
            assertClean(root, missing: destinationURL)
        }
    }

    private static func flattenAlpha(_ root: URL) throws {
        let sourceURL = root.appendingPathComponent("alpha.heic")
        let destinationURL = root.appendingPathComponent("alpha.jpg")
        try writeHEIC(makeImage(64, 32) { ctx, w, h in
            ctx.clear(CGRect(x: 0, y: 0, width: w / 2, height: h))
            fill(ctx, w / 2, 0, w / 2, h, 1, 0, 0)
        }, sourceURL, 1)
        try FinderImageConversionService.convertHEICToJPEG(sourceURL: sourceURL, destinationURL: destinationURL)
        let jpeg = decode(destinationURL)
        assertColor(jpeg, 16, 16, (255, 255, 255), "alpha to white")
        assertColor(jpeg, 48, 16, red, "opaque red")
        assertClean(root, missing: nil)
    }

    private static func makeImage(_ w: Int, _ h: Int, paint: (CGContext, CGFloat, CGFloat) -> Void) -> CGImage {
        let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        paint(ctx, CGFloat(w), CGFloat(h))
        return ctx.makeImage()!
    }

    private static func fill(_ ctx: CGContext, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat) {
        ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: x, y: y, width: w, height: h))
    }

    private static func writeHEIC(_ image: CGImage, _ url: URL, _ orientation: Int) throws {
        try write(image, url, .heic, [
            kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 1.0,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.7749,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 122.4194,
                kCGImagePropertyGPSLongitudeRef: "W",
            ],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCObjectName: "secret"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "Private Camera"],
        ])
    }

    private static func write(_ image: CGImage, _ url: URL, _ type: UTType, _ properties: [CFString: Any] = [:]) throws {
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        check(CGImageDestinationFinalize(destination), "could not write \(url.lastPathComponent)")
    }

    private static func decode(_ url: URL) -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            fatalError("Could not decode \(url.path)")
        }
        return image
    }

    private static func properties(_ url: URL) -> [String: Any] {
        CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, nil) as! [String: Any]
    }

    private static func type(_ url: URL) -> String {
        CGImageSourceGetType(CGImageSourceCreateWithURL(url as CFURL, nil)!)! as String
    }

    private static func sample(_ image: CGImage, _ x: Int, _ yFromTop: Int) -> RGB {
        var pixel = [UInt8](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: -x, y: yFromTop - (image.height - 1), width: image.width, height: image.height))
        }
        return (pixel[0], pixel[1], pixel[2])
    }

    private static func assertQuadrants(_ image: CGImage, _ w: Int, _ h: Int, _ tl: RGB, _ tr: RGB, _ bl: RGB, _ br: RGB) {
        assertColor(image, w / 4, h / 4, tl, "TL")
        assertColor(image, w * 3 / 4, h / 4, tr, "TR")
        assertColor(image, w / 4, h * 3 / 4, bl, "BL")
        assertColor(image, w * 3 / 4, h * 3 / 4, br, "BR")
    }

    private static func assertColor(_ image: CGImage, _ x: Int, _ y: Int, _ expected: RGB, _ name: String) {
        let pixel = sample(image, x, y)
        func near(_ a: UInt8, _ b: UInt8) -> Bool { abs(Int(a) - Int(b)) < 40 }
        check(
            near(pixel.0, expected.0) && near(pixel.1, expected.1) && near(pixel.2, expected.2),
            "\(name): expected \(expected) at (\(x), \(y)), got \(pixel)"
        )
    }

    private static func assertClean(_ directory: URL, missing: URL?) {
        if let missing {
            check(!FileManager.default.fileExists(atPath: missing.path), "wrote \(missing.lastPathComponent)")
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        check(!names.contains { $0.hasPrefix(".snap-") }, "left staging file")
    }

    private static func check(_ condition: Bool, _ message: String) {
        if !condition { fatalError(message) }
    }
}
