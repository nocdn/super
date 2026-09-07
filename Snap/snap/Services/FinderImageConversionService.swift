//
//  FinderImageConversionService.swift
//  snap
//
//  Converts a HEIC image to a metadata-stripped JPEG copy.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum FinderImageConversionService {
    private static let heicTypeIdentifiers: Set<String> = [
        "public.heic",
        "public.heics",
        "public.heif",
    ]

    static func convertHEICToJPEG(sourceURL: URL, destinationURL: URL) throws {
        try autoreleasepool {
            let fileManager = FileManager.default
            guard !fileManager.fileExists(atPath: destinationURL.path) else {
                throw ConversionError.destinationExists
            }
            guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
                throw ConversionError.decodeFailed
            }
            guard let typeIdentifier = CGImageSourceGetType(source) as String?,
                  heicTypeIdentifiers.contains(typeIdentifier) else {
                throw ConversionError.unsupportedSourceFormat
            }

            let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
            guard let properties = CGImageSourceCopyPropertiesAtIndex(
                source, primaryIndex, nil
            ) as? [String: Any],
                let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
                width > 0, height > 0 else {
                throw ConversionError.decodeFailed
            }

            // Force a full-sized decode, not an embedded preview, and bake in
            // orientation before discarding the source metadata.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(
                source, primaryIndex, options as CFDictionary
            ) else {
                throw ConversionError.decodeFailed
            }
            let orientation = properties[kCGImagePropertyOrientation as String] as? Int ?? 1
            let swapsAxes = (5...8).contains(orientation)
            guard image.width == (swapsAxes ? height : width),
                  image.height == (swapsAxes ? width : height),
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil,
                      width: image.width,
                      height: image.height,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                throw ConversionError.decodeFailed
            }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            context.fill(bounds)
            context.draw(image, in: bounds)
            guard let flattened = context.makeImage() else {
                throw ConversionError.decodeFailed
            }

            let encodedData = NSMutableData()
            guard let encoder = CGImageDestinationCreateWithData(
                encodedData, UTType.jpeg.identifier as CFString, 1, nil
            ) else {
                throw ConversionError.writeFailed
            }
            // Fresh sRGB pixels retain no source EXIF/GPS/XMP or custom profile.
            CGImageDestinationAddImage(encoder, flattened, [
                kCGImageDestinationLossyCompressionQuality: 0.95,
            ] as CFDictionary)
            guard CGImageDestinationFinalize(encoder),
                  let encodedSource = CGImageSourceCreateWithData(encodedData, nil) else {
                throw ConversionError.writeFailed
            }

            let stagedURL = destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".snap-\(UUID().uuidString).jpg")
            defer { try? fileManager.removeItem(at: stagedURL) }
            guard let destination = CGImageDestinationCreateWithURL(
                stagedURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil
            ) else {
                throw ConversionError.writeFailed
            }
            // ImageIO generates basic EXIF while encoding. Remove it without
            // recompressing pixels; CopyImageSource also finalizes the file.
            guard CGImageDestinationCopyImageSource(destination, encodedSource, [
                kCGImageDestinationMetadata: CGImageMetadataCreateMutable(),
                kCGImageMetadataShouldExcludeXMP: true,
            ] as CFDictionary, nil) else {
                throw ConversionError.writeFailed
            }
            // moveItem refuses to overwrite a destination created during encoding.
            try fileManager.moveItem(at: stagedURL, to: destinationURL)
        }
    }

    enum ConversionError: LocalizedError {
        case unsupportedSourceFormat
        case decodeFailed
        case destinationExists
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .unsupportedSourceFormat:
                return "This image file is not HEIC."
            case .decodeFailed:
                return "The HEIC image could not be decoded."
            case .destinationExists:
                return "A file already exists at the destination."
            case .writeFailed:
                return "Could not write the JPEG file."
            }
        }
    }
}
