import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Full-resolution HEIC/HEIF → JPEG using ImageIO.
///
/// `CGImageDestinationAddImageFromSource` re-encodes the primary frame at the
/// original pixel size and copies source metadata (orientation, EXIF, GPS,
/// color profile). JPEG is lossy; 0.95 matches Quick Chat’s conversion.
enum HEICImageConverter {
    static let jpegQuality: CGFloat = 0.95
    static let maximumSourceByteCount = 80 * 1_024 * 1_024

    static let heicFamilyExtensions: Set<String> = [
        "heic", "heif", "hif", "heics",
    ]

    static func isHEICFamily(_ type: UTType) -> Bool {
        type.conforms(to: .heic)
            || type.conforms(to: .heif)
            || type.identifier == "public.heic"
            || type.identifier == "public.heif"
            || type.identifier == "public.heics"
    }

    static func isHEICFamilyIdentifier(_ identifier: String) -> Bool {
        if identifier == "public.heic"
            || identifier == "public.heif"
            || identifier == "public.heics" {
            return true
        }
        guard let type = UTType(identifier) else {
            return false
        }
        return isHEICFamily(type)
    }

    static func isHEICFile(at url: URL) -> Bool {
        let pathExtension = url.pathExtension.lowercased()
        if heicFamilyExtensions.contains(pathExtension) {
            return true
        }
        if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
           isHEICFamily(contentType) {
            return true
        }
        if let extensionType = UTType(filenameExtension: pathExtension) {
            return isHEICFamily(extensionType)
        }
        return false
    }

    static func isHEICImageData(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let typeIdentifier = CGImageSourceGetType(source) as String? else {
            return false
        }
        return isHEICFamilyIdentifier(typeIdentifier)
    }

    static func jpegData(fromHEIC data: Data) throws -> Data {
        try jpegData(fromImage: data, requireHEIC: true)
    }

    /// Encodes any ImageIO-readable image as JPEG. Used when the original HEIC
    /// file is unreadable (Notes sandbox temp files) but the pasteboard still
    /// carries RTFD/TIFF bytes of the same photo.
    static func jpegData(fromAnyImage data: Data) throws -> Data {
        try jpegData(fromImage: data, requireHEIC: false)
    }

    static func jpegData(fromHEICFile url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if fileSize > maximumSourceByteCount {
            throw HEICConversionError.sourceTooLarge(fileSize)
        }

        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            if let status = try? url.resourceValues(
                forKeys: [.ubiquitousItemDownloadingStatusKey]
            ).ubiquitousItemDownloadingStatus, status != .current {
                throw HEICConversionError.fileNotDownloaded
            }
            throw HEICConversionError.readFailed(error)
        }
        return try jpegData(fromHEIC: data)
    }

    private static func jpegData(fromImage data: Data, requireHEIC: Bool) throws -> Data {
        guard !data.isEmpty else {
            throw HEICConversionError.emptySource
        }
        guard data.count <= maximumSourceByteCount else {
            throw HEICConversionError.sourceTooLarge(data.count)
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw HEICConversionError.unableToReadSource
        }

        let typeIdentifier = CGImageSourceGetType(source) as String?
        if requireHEIC {
            if let typeIdentifier, let sourceType = UTType(typeIdentifier),
               !isHEICFamily(sourceType) {
                throw HEICConversionError.notHEIC(typeIdentifier)
            }
        } else if let typeIdentifier, let sourceType = UTType(typeIdentifier),
                  sourceType.conforms(to: .jpeg) {
            return data
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw HEICConversionError.unableToCreateDestination
        }

        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: jpegQuality,
        ]
        CGImageDestinationAddImageFromSource(
            destination,
            source,
            0,
            options as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw HEICConversionError.finalizeFailed
        }
        return output as Data
    }
}

enum HEICConversionError: LocalizedError {
    case emptySource
    case sourceTooLarge(Int)
    case fileNotDownloaded
    case readFailed(Error)
    case unableToReadSource
    case notHEIC(String)
    case unableToCreateDestination
    case finalizeFailed
    case promiseFailed
    case promiseTimedOut

    var errorDescription: String? {
        switch self {
        case .emptySource:
            return "HEIC image data was empty."
        case .sourceTooLarge(let byteCount):
            return "HEIC image is too large to convert (\(byteCount) bytes)."
        case .fileNotDownloaded:
            return "HEIC file is not downloaded locally."
        case .readFailed(let error):
            return "Could not read the HEIC file: \(error.localizedDescription)"
        case .unableToReadSource:
            return "Could not read the HEIC/HEIF image."
        case .notHEIC(let typeIdentifier):
            return "Clipboard image is not HEIC/HEIF (\(typeIdentifier))."
        case .unableToCreateDestination:
            return "Could not create a JPEG destination."
        case .finalizeFailed:
            return "Could not encode the JPEG image."
        case .promiseFailed:
            return "Could not receive the promised HEIC file."
        case .promiseTimedOut:
            return "Timed out waiting for the promised HEIC file."
        }
    }
}
