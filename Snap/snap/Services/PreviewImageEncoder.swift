import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum PreviewImageEncoder {
    private static let formats: [String: UTType] = [
        "png": .png, "jpg": .jpeg, "jpeg": .jpeg, "gif": .gif,
        "tif": .tiff, "tiff": .tiff, "heic": .heic, "heif": .heic, "bmp": .bmp,
    ]

    static var supportedExtensions: Set<String> {
        let encoders = Set(CGImageDestinationCopyTypeIdentifiers() as! [String])
        return Set(formats.compactMap { encoders.contains($0.value.identifier) ? $0.key : nil })
    }

    static func write(_ image: CGImage, to url: URL) throws {
        guard let type = formats[url.pathExtension.lowercased()],
              let destination = CGImageDestinationCreateWithURL(
                url as CFURL, type.identifier as CFString, 1, nil
              ) else { throw EncodingError.failed }
        var output = image
        // Formats without alpha need an explicit background rather than black.
        if type == .jpeg || type == .bmp {
            guard let context = CGContext(
                data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { throw EncodingError.failed }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(bounds)
            context.draw(image, in: bounds)
            guard let flattened = context.makeImage() else { throw EncodingError.failed }
            output = flattened
        }
        CGImageDestinationAddImage(destination, output, [
            kCGImageDestinationLossyCompressionQuality: 0.95,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw EncodingError.failed }
    }

    enum EncodingError: LocalizedError {
        case failed
        var errorDescription: String? { "Couldn't convert the image" }
    }
}
