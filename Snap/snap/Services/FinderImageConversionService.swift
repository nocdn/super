//
//  FinderImageConversionService.swift
//  snap
//
//  Converts an image to a metadata-stripped copy in another format: JPEG,
//  PNG, HEIC, AVIF and TIFF with ImageIO, WebP and JPEG XL with Homebrew's
//  cwebp and cjxl (macOS reads both but can't write them). The orientation
//  is baked into the pixels and EXIF, GPS, IPTC and XMP are left behind,
//  so a converted copy never carries more than its pixels and colours.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum FinderImageConversionService {
    enum Target: String, CaseIterable, Sendable {
        case jpg, png, heic, avif, webp, jxl, tiff

        /// What writes it: ImageIO, or a command-line encoder.
        fileprivate var encoder: Encoder {
            switch self {
            case .jpg: return .imageIO(UTType.jpeg.identifier, quality: 0.95)
            case .png: return .imageIO(UTType.png.identifier, quality: nil)
            case .heic: return .imageIO(UTType.heic.identifier, quality: 0.9)
            case .avif: return .imageIO("public.avif", quality: 0.9)
            case .tiff: return .imageIO(UTType.tiff.identifier, quality: nil)
            case .webp: return .tool(Tool.cwebp)
            case .jxl: return .tool(Tool.cjxl)
            }
        }
    }

    /// A Homebrew encoder, and how to get it if it's missing.
    struct Tool: Sendable {
        let name: String
        let formula: String
        let arguments: @Sendable (_ input: String, _ output: String) -> [String]

        static let cwebp = Tool(name: "cwebp", formula: "webp") { input, output in
            ["-quiet", "-q", "90", "-metadata", "icc", input, "-o", output]
        }
        static let cjxl = Tool(name: "cjxl", formula: "jpeg-xl") { input, output in
            [input, output, "--distance=1", "--quiet"]
        }

        var url: URL? {
            ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
                .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
    }

    fileprivate enum Encoder {
        case imageIO(String, quality: Double?)
        case tool(Tool)
    }

    private static let heicTypeIdentifiers: Set<String> = [
        "public.heic",
        "public.heics",
        "public.heif",
    ]

    static func convertHEICToJPEG(sourceURL: URL, destinationURL: URL) throws {
        try convert(sourceURL: sourceURL, to: .jpg, destinationURL: destinationURL, requiringHEIC: true)
    }

    /// Writes `sourceURL` (any image macOS can read) as `target` at
    /// `destinationURL`, which must not exist yet.
    static func convert(sourceURL: URL, to target: Target, destinationURL: URL) throws {
        try convert(sourceURL: sourceURL, to: target, destinationURL: destinationURL, requiringHEIC: false)
    }

    private static func convert(
        sourceURL: URL,
        to target: Target,
        destinationURL: URL,
        requiringHEIC: Bool
    ) throws {
        try autoreleasepool {
            let fileManager = FileManager.default
            guard !fileManager.fileExists(atPath: destinationURL.path) else {
                throw ConversionError.destinationExists
            }
            if case .tool(let tool) = target.encoder, tool.url == nil {
                throw ConversionError.encoderMissing(tool: tool.name, formula: tool.formula)
            }
            guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
                throw ConversionError.decodeFailed
            }
            if requiringHEIC {
                guard let typeIdentifier = CGImageSourceGetType(source) as String?,
                      heicTypeIdentifiers.contains(typeIdentifier) else {
                    throw ConversionError.unsupportedSourceFormat
                }
            }
            let image = try orientedImage(from: source)
            let stagedURL = destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".snap-\(UUID().uuidString).\(target.rawValue)")
            defer { try? fileManager.removeItem(at: stagedURL) }
            try encode(image, as: target, to: stagedURL)
            // moveItem refuses to overwrite a destination created during encoding.
            try fileManager.moveItem(at: stagedURL, to: destinationURL)
        }
    }

    /// Whether `target` can be written here (its encoder, if not ImageIO, is
    /// installed).
    static func canEncode(_ target: Target) -> Bool {
        switch target.encoder {
        case .imageIO(let type, _):
            return (CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []).contains(type)
        case .tool(let tool):
            return tool.url != nil
        }
    }

    /// Writes `image` as `target` at `url` (over nothing there yet), with
    /// no metadata beyond its colour profile.
    static func encode(_ image: CGImage, as target: Target, to url: URL) throws {
        switch target.encoder {
        case .imageIO(let type, let quality) where target == .jpg:
            try writeJPEG(image, type: type, quality: quality ?? 0.95, to: url)
        case .imageIO(let type, let quality):
            try write(image, type: type, quality: quality, to: url)
        case .tool(let tool):
            guard let toolURL = tool.url else {
                throw ConversionError.encoderMissing(tool: tool.name, formula: tool.formula)
            }
            // The encoders read PNG well; giving them one made here keeps
            // the orientation baked in and the metadata out.
            let inputURL = url.deletingLastPathComponent()
                .appendingPathComponent(".snap-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: inputURL) }
            try write(image, type: UTType.png.identifier, quality: nil, to: inputURL)
            try run(toolURL, arguments: tool.arguments(inputURL.path, url.path))
        }
    }

    /// The primary image at full size, its orientation applied.
    private static func orientedImage(from source: CGImageSource) throws -> CGImage {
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
              image.height == (swapsAxes ? width : height) else {
            throw ConversionError.decodeFailed
        }
        return image
    }

    /// Fresh pixels (keeping transparency and the colour profile), with no
    /// metadata from the source.
    private static func write(_ image: CGImage, type: String, quality: Double?, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw ConversionError.writeFailed
        }
        var properties: [CFString: Any] = [:]
        if let quality {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ConversionError.writeFailed
        }
    }

    /// JPEG has no transparency: flattened onto white, as fresh sRGB pixels.
    private static func writeJPEG(_ image: CGImage, type: String, quality: Double, to stagedURL: URL) throws {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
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
            encodedData, type as CFString, 1, nil
        ) else {
            throw ConversionError.writeFailed
        }
        // Fresh sRGB pixels retain no source EXIF/GPS/XMP or custom profile.
        CGImageDestinationAddImage(encoder, flattened, [
            kCGImageDestinationLossyCompressionQuality: quality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(encoder),
              let encodedSource = CGImageSourceCreateWithData(encodedData, nil) else {
            throw ConversionError.writeFailed
        }

        guard let destination = CGImageDestinationCreateWithURL(
            stagedURL as CFURL, type as CFString, 1, nil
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
    }

    private static func run(_ executableURL: URL, arguments: [String]) throws {
        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        do {
            try process.run()
        } catch {
            throw ConversionError.encoderFailed(executableURL.lastPathComponent, error.localizedDescription)
        }
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ConversionError.encoderFailed(
                executableURL.lastPathComponent,
                detail?.isEmpty == false ? detail : nil
            )
        }
    }

    enum ConversionError: LocalizedError {
        case unsupportedSourceFormat
        case decodeFailed
        case destinationExists
        case writeFailed
        case encoderMissing(tool: String, formula: String)
        case encoderFailed(String, String?)

        var errorDescription: String? {
            switch self {
            case .unsupportedSourceFormat:
                return "This image file is not HEIC."
            case .decodeFailed:
                return "The image could not be decoded."
            case .destinationExists:
                return "A file already exists at the destination."
            case .writeFailed:
                return "Could not write the converted image."
            case let .encoderMissing(tool, formula):
                return "Converting to this format needs \(tool). Install it with: brew install \(formula)"
            case let .encoderFailed(tool, detail):
                return detail ?? "\(tool) could not convert the image."
            }
        }
    }
}
