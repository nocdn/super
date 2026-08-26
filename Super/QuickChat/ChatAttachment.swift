//
//  ChatAttachment.swift
//  testing-chat
//
//  Lightweight attachment metadata shared by the composer and transcript.
//

import AppKit
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct ChatAttachment: Identifiable, Equatable, Codable, Sendable {
    private nonisolated static let maximumExtractedCharacters = 240_000
    private nonisolated static let maximumImagePixelSize = 1_800
    /// High-quality JPEG for local HEIC→JPEG conversion (full pixel resolution).
    private nonisolated static let heicConversionJPEGQuality: CGFloat = 0.95
    /// Max edge for UI tiles — keeps preview bytes tiny.
    private nonisolated static let displayThumbnailMaxPixelSize = 256
    /// Quality for the small UI preview JPEG stored on the attachment.
    private nonisolated static let displayThumbnailJPEGQuality: CGFloat = 0.72

    let id: UUID
    let url: URL?
    let imageData: Data?
    let filename: String
    let isImage: Bool
    /// Original file path used for composer dedupe after HEIC→JPEG clears `url`.
    let sourceFileURL: URL?
    /// Small JPEG (≤256px) for tiles. Avoids re-decoding full images during scroll.
    /// Not persisted to history JSON (rebuilt once per process via cache).
    let previewThumbnailData: Data?

    private enum CodingKeys: String, CodingKey {
        case id
        case url
        case imageData
        case filename
        case isImage
        case sourceFileURL
        // previewThumbnailData intentionally omitted from disk — keeps history
        // compact; UI regenerates previews via AttachmentPreviewCache.
    }

    nonisolated init(
        id: UUID = UUID(),
        url: URL? = nil,
        imageData: Data? = nil,
        filename: String,
        isImage: Bool,
        sourceFileURL: URL? = nil,
        previewThumbnailData: Data? = nil
    ) {
        self.id = id
        self.url = url
        self.imageData = imageData
        self.filename = filename
        self.isImage = isImage
        self.sourceFileURL = sourceFileURL ?? url
        self.previewThumbnailData = previewThumbnailData
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        url = try container.decodeIfPresent(URL.self, forKey: .url)
        imageData = try container.decodeIfPresent(Data.self, forKey: .imageData)
        filename = try container.decode(String.self, forKey: .filename)
        isImage = try container.decode(Bool.self, forKey: .isImage)
        sourceFileURL = try container.decodeIfPresent(URL.self, forKey: .sourceFileURL)
        previewThumbnailData = nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(url, forKey: .url)
        try container.encodeIfPresent(imageData, forKey: .imageData)
        try container.encode(filename, forKey: .filename)
        try container.encode(isImage, forKey: .isImage)
        try container.encodeIfPresent(sourceFileURL, forKey: .sourceFileURL)
    }

    nonisolated init(fileURL: URL) {
        let normalizedURL = fileURL.standardizedFileURL
        let resourceType = try? normalizedURL.resourceValues(
            forKeys: [.contentTypeKey]
        ).contentType
        let extensionType = UTType(filenameExtension: normalizedURL.pathExtension)

        self.init(
            url: normalizedURL,
            filename: normalizedURL.lastPathComponent,
            isImage: resourceType?.conforms(to: .image)
                ?? extensionType?.conforms(to: .image)
                ?? false,
            sourceFileURL: normalizedURL,
            previewThumbnailData: nil
        )
    }

    init?(pastedImage: NSImage) {
        // Preview is generated off the main actor after append — pasteboard
        // TIFF can be multi‑megabyte and must not decode on the UI thread.
        guard let imageData = pastedImage.tiffRepresentation else { return nil }
        self.init(
            imageData: imageData,
            filename: "Pasted Image.tiff",
            isImage: true,
            sourceFileURL: nil,
            previewThumbnailData: nil
        )
    }

    var displayName: String {
        let value = (filename as NSString).deletingPathExtension
        return value.isEmpty ? filename : value
    }

    var displayExtension: String {
        let value = (filename as NSString).pathExtension.uppercased()
        return value.isEmpty ? "FILE" : value
    }

    /// Stable path for “already attached” checks (survives HEIC→JPEG).
    nonisolated var dedupeFileURL: URL? {
        (sourceFileURL ?? url)?.standardizedFileURL
    }

    /// Identity used by UI to know when a cached preview must be rebuilt
    /// (same id after HEIC→JPEG still changes payload size / name).
    var previewCacheKey: String {
        "\(id.uuidString)|\(filename)|\(payloadByteCount ?? -1)|\(previewThumbnailData?.count ?? 0)"
    }

    /// Compact one-line description for `/tmp/super-quick-chat.log`.
    /// Avoids ImageIO when possible so logging itself is cheap on the main actor.
    nonisolated var runtimeLogSummary: String {
        var parts: [String] = [
            "id=\(id.uuidString.prefix(8))",
            "name=\(filename)",
            "image=\(isImage)",
        ]
        if isImage {
            parts.append("needsJPEG=\(requiresJPEGConversion)")
            parts.append("hasPreview=\(previewThumbnailData != nil)")
        }
        if let byteCount = payloadByteCount {
            parts.append("bytes=\(byteCount)")
        }
        if let source = dedupeFileURL?.path {
            parts.append("source=\(source)")
        } else if imageData != nil {
            parts.append("source=inline-data")
        }
        return parts.joined(separator: " ")
    }

    /// Heavier diagnostics (pixels / UTI / metadata). Prefer calling off the
    /// main actor or only at conversion/send boundaries — not on every frame.
    nonisolated func runtimeLogSummaryDetailed() -> String {
        var parts = [runtimeLogSummary]
        guard isImage else { return parts.joined(separator: " ") }

        if let diagnostics = Self.imageDiagnostics(url: url, imageData: imageData) {
            parts.append("pixels=\(diagnostics.width)x\(diagnostics.height)")
            parts.append("uti=\(diagnostics.uti)")
            parts.append(diagnostics.metadataFlags)
        }
        return parts.joined(separator: " ")
    }

    /// Byte size of the attached payload (file or inline data), if known.
    nonisolated var payloadByteCount: Int? {
        if let imageData {
            return imageData.count
        }
        guard let url else { return nil }
        return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? nil
    }

    /// UI tile image. Only returns a pre-generated preview — never decodes full
    /// multi‑MP payloads synchronously (that path caused composer scroll lag).
    var thumbnail: NSImage? {
        guard isImage, let previewThumbnailData else { return nil }
        return NSImage(data: previewThumbnailData)
    }

    /// HEIC/HEIF detection kept cheap for main-thread use (extension / UTI /
    /// content type). Full ImageIO UTI sniff only when necessary for inline data.
    nonisolated var requiresJPEGConversion: Bool {
        guard isImage else { return false }

        let pathExtension = (filename as NSString).pathExtension.lowercased()
        if Self.heicFamilyExtensions.contains(pathExtension) {
            return true
        }
        if let extensionType = UTType(filenameExtension: pathExtension),
           Self.isHEICFamily(extensionType) {
            return true
        }

        if let url {
            let urlExtension = url.pathExtension.lowercased()
            if Self.heicFamilyExtensions.contains(urlExtension) {
                return true
            }
            if let contentType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
               Self.isHEICFamily(contentType) {
                return true
            }
        }

        // Inline image data without a HEIC-like name — rare; sniff type only.
        if imageData != nil,
           let uti = Self.imageTypeIdentifier(url: url, imageData: imageData),
           let sourceType = UTType(uti),
           Self.isHEICFamily(sourceType) {
            return true
        }

        return false
    }

    nonisolated var hasInlineImagePayload: Bool {
        guard isImage, url == nil, let imageData else { return false }
        return !imageData.isEmpty
    }

    /// Off-main: build a small UI preview JPEG and return a copy of this
    /// attachment that carries it. No-op for non-images or when already present.
    nonisolated func withGeneratedPreviewThumbnail() -> ChatAttachment {
        guard isImage else { return self }
        if previewThumbnailData != nil { return self }

        let data: Data?
        if let imageData {
            data = Self.makeDisplayThumbnailJPEGData(data: imageData)
        } else if let url {
            data = Self.makeDisplayThumbnailJPEGData(url: url)
        } else {
            data = nil
        }
        guard let data else { return self }

        return ChatAttachment(
            id: id,
            url: url,
            imageData: imageData,
            filename: filename,
            isImage: isImage,
            sourceFileURL: sourceFileURL,
            previewThumbnailData: data
        )
    }

    /// Full-resolution JPEG conversion that preserves source image metadata
    /// (EXIF, orientation, GPS, etc.) via ImageIO.
    ///
    /// Safe to call off the main actor. Returns a replacement attachment that
    /// keeps `id` stable so the composer tile does not re-animate.
    /// For HEIC image sequences (`.heics`), only the primary frame (index 0)
    /// is converted — matching typical photo attach behavior.
    /// Also bakes a small UI preview so the main actor never re-decodes the
    /// full-resolution JPEG for tiles.
    nonisolated func convertedToJPEGPreservingMetadata() throws -> ChatAttachment {
        let sourceData = try Self.loadImageSourceData(url: url, imageData: imageData)
        guard let source = CGImageSourceCreateWithData(sourceData as CFData, nil) else {
            throw JPEGConversionError.unableToReadSource
        }

        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            )
        else {
            throw JPEGConversionError.unableToCreateDestination
        }

        // `AddImageFromSource` re-encodes at full pixel size and copies metadata
        // from the image source (orientation, EXIF, GPS, color profile, …).
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: Self.heicConversionJPEGQuality,
        ]
        CGImageDestinationAddImageFromSource(
            destination,
            source,
            0,
            options as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw JPEGConversionError.finalizeFailed
        }

        let jpegData = output as Data
        let baseName = (filename as NSString).deletingPathExtension
        let jpegFilename = (baseName.isEmpty ? "Image" : baseName) + ".jpg"
        let preview = Self.makeDisplayThumbnailJPEGData(data: jpegData)

        return ChatAttachment(
            id: id,
            url: nil,
            imageData: jpegData,
            filename: jpegFilename,
            isImage: true,
            sourceFileURL: sourceFileURL ?? url,
            previewThumbnailData: preview
        )
    }

    /// Writes inline image bytes to Super-managed Application Support storage
    /// and returns lightweight metadata for history JSON. Existing file-backed
    /// attachments are left untouched.
    nonisolated func externalizedForHistory(
        in directoryURL: URL? = nil
    ) throws -> ChatAttachment {
        guard hasInlineImagePayload, let imageData else { return self }

        let directoryURL = directoryURL ?? Self.managedAttachmentDirectoryURL
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let destinationURL = directoryURL.appendingPathComponent(
            "\(id.uuidString.lowercased()).\(Self.storageFileExtension(for: self))",
            isDirectory: false
        )
        let existingData = try? Data(
            contentsOf: destinationURL,
            options: .mappedIfSafe
        )
        if existingData != imageData {
            try imageData.write(to: destinationURL, options: .atomic)
        }

        return ChatAttachment(
            id: id,
            url: destinationURL,
            imageData: nil,
            filename: filename,
            isImage: isImage,
            sourceFileURL: sourceFileURL,
            previewThumbnailData: previewThumbnailData
        )
    }

    /// Startup-only garbage collection. At this point no unsaved draft can own
    /// a managed file, so every unreferenced sidecar is stale.
    nonisolated static func pruneManagedHistoryFiles(
        keeping referencedURLs: Set<URL>,
        in directoryURL: URL? = nil
    ) -> (removed: Int, failed: Int) {
        let directoryURL = directoryURL ?? managedAttachmentDirectoryURL
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }

        let referencedPaths = Set(referencedURLs.map { $0.standardizedFileURL.path })
        var removed = 0
        var failed = 0
        for fileURL in files {
            let isRegularFile = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey]
            ).isRegularFile
            guard isRegularFile == true,
                  !referencedPaths.contains(fileURL.standardizedFileURL.path) else {
                continue
            }
            do {
                try FileManager.default.removeItem(at: fileURL)
                removed += 1
            } catch {
                failed += 1
            }
        }
        return (removed, failed)
    }

    private nonisolated static let managedAttachmentDirectoryURL: URL = {
        let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        let directoryName = Bundle.main.bundleIdentifier ?? "bartoszbak.org.Super"
        return root
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent("QuickChatAttachments", isDirectory: true)
    }()

    private nonisolated static func storageFileExtension(
        for attachment: ChatAttachment
    ) -> String {
        if let uti = imageTypeIdentifier(
            url: attachment.url,
            imageData: attachment.imageData
        ), let type = UTType(uti), let preferred = type.preferredFilenameExtension {
            return preferred.lowercased()
        }
        let filenameExtension = (attachment.filename as NSString)
            .pathExtension
            .lowercased()
        let isSafe = !filenameExtension.isEmpty
            && filenameExtension.count <= 12
            && filenameExtension.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0)
            }
        return isSafe ? filenameExtension : "img"
    }

    private nonisolated static let heicFamilyExtensions: Set<String> = [
        "heic", "heif", "hif", "heics",
    ]

    private nonisolated static func isHEICFamily(_ type: UTType) -> Bool {
        type.conforms(to: .heic)
            || type.conforms(to: .heif)
            || type.identifier == "public.heic"
            || type.identifier == "public.heif"
            || type.identifier == "public.heics"
    }

    private nonisolated static func loadImageSourceData(
        url: URL?,
        imageData: Data?
    ) throws -> Data {
        if let imageData, !imageData.isEmpty {
            return imageData
        }
        guard let url else {
            throw JPEGConversionError.noSource
        }
        do {
            return try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw JPEGConversionError.readFailed(error)
        }
    }

    private struct ImageDiagnostics: Sendable {
        let width: Int
        let height: Int
        let uti: String
        let metadataFlags: String
    }

    private nonisolated static func imageDiagnostics(
        url: URL?,
        imageData: Data?
    ) -> ImageDiagnostics? {
        guard let source = imageSource(url: url, imageData: imageData) else {
            return nil
        }
        let uti = (CGImageSourceGetType(source) as String?) ?? "unknown"
        guard
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any]
        else {
            return ImageDiagnostics(
                width: 0,
                height: 0,
                uti: uti,
                metadataFlags: "meta=none"
            )
        }

        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        var flags: [String] = []
        if properties[kCGImagePropertyExifDictionary] != nil { flags.append("exif") }
        if properties[kCGImagePropertyTIFFDictionary] != nil { flags.append("tiff") }
        if properties[kCGImagePropertyGPSDictionary] != nil { flags.append("gps") }
        if properties[kCGImagePropertyOrientation] != nil { flags.append("orientation") }
        if properties[kCGImagePropertyProfileName] != nil { flags.append("icc") }

        return ImageDiagnostics(
            width: width,
            height: height,
            uti: uti,
            metadataFlags: flags.isEmpty ? "meta=none" : "meta=\(flags.joined(separator: "+"))"
        )
    }

    private nonisolated static func imageTypeIdentifier(
        url: URL?,
        imageData: Data?
    ) -> String? {
        guard let source = imageSource(url: url, imageData: imageData) else {
            return nil
        }
        return CGImageSourceGetType(source) as String?
    }

    private nonisolated static func imageSource(
        url: URL?,
        imageData: Data?
    ) -> CGImageSource? {
        if let imageData {
            return CGImageSourceCreateWithData(imageData as CFData, nil)
        }
        if let url {
            return CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        return nil
    }

    /// Builds a small JPEG suitable for UI tiles (not the full-resolution payload).
    nonisolated static func makeDisplayThumbnailJPEGData(data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return makeDisplayThumbnailJPEGData(source: source)
    }

    nonisolated static func makeDisplayThumbnailJPEGData(url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return makeDisplayThumbnailJPEGData(source: source)
    }

    private nonisolated static func makeDisplayThumbnailJPEGData(
        source: CGImageSource
    ) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: displayThumbnailMaxPixelSize,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard
            let cgImage = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                options as CFDictionary
            )
        else {
            return nil
        }

        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            )
        else {
            return nil
        }
        CGImageDestinationAddImage(
            destination,
            cgImage,
            [
                kCGImageDestinationLossyCompressionQuality: displayThumbnailJPEGQuality,
            ] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    enum JPEGConversionError: Error, LocalizedError {
        case noSource
        case unableToReadSource
        case unableToCreateDestination
        case finalizeFailed
        case readFailed(Error)

        var errorDescription: String? {
            switch self {
            case .noSource:
                return "No image data available to convert."
            case .unableToReadSource:
                return "Could not read the image."
            case .unableToCreateDestination:
                return "Could not create a JPEG destination."
            case .finalizeFailed:
                return "JPEG conversion failed while finalizing output."
            case .readFailed(let error):
                return "Could not read image file: \(error.localizedDescription)"
            }
        }
    }

    /// A provider-compatible base64 JPEG for vision-capable chat models.
    func modelImageDataURL() -> String? {
        guard isImage, let sourceData = attachmentData() else { return nil }
        guard
            let source = CGImageSourceCreateWithData(sourceData as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: Self.maximumImagePixelSize,
                ] as CFDictionary
            )
        else {
            return nil
        }

        let output = NSMutableData()
        guard
            let destination = CGImageDestinationCreateWithData(
                output,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            )
        else {
            return nil
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [
                kCGImageDestinationLossyCompressionQuality: 0.84,
            ] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }

        return "data:image/jpeg;base64,\(output.base64EncodedString())"
    }

    /// Extracts readable local content for text-based model input.
    func modelTextContent() -> String? {
        guard !isImage, let url else { return nil }
        let fileExtension = url.pathExtension.lowercased()

        if fileExtension == "pdf" {
            return extractedPDFText(from: url)
        }

        if ["rtf", "rtfd"].contains(fileExtension),
           let attributed = try? NSAttributedString(
               url: url,
               options: [:],
               documentAttributes: nil
           ) {
            return limited(attributed.string)
        }

        guard isTextLike(url: url, fileExtension: fileExtension) else {
            return nil
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            return nil
        }

        let decoded = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .utf16LittleEndian)
            ?? String(data: data, encoding: .utf16BigEndian)
            ?? String(data: data, encoding: .isoLatin1)
        return decoded.map(limited)
    }

    private func attachmentData() -> Data? {
        if let imageData {
            return imageData
        }
        guard let url else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    private func extractedPDFText(from url: URL) -> String? {
        guard let document = PDFDocument(url: url) else { return nil }

        var pages: [String] = []
        var characterCount = 0
        for index in 0..<document.pageCount {
            guard let pageText = document.page(at: index)?.string, !pageText.isEmpty else {
                continue
            }
            let heading = "\n--- Page \(index + 1) ---\n"
            let remaining = Self.maximumExtractedCharacters - characterCount
            guard remaining > heading.count else { break }
            let excerpt = String(pageText.prefix(remaining - heading.count))
            pages.append(heading + excerpt)
            characterCount += heading.count + excerpt.count
            if characterCount >= Self.maximumExtractedCharacters {
                break
            }
        }
        guard !pages.isEmpty else { return nil }
        return pages.joined()
    }

    private func isTextLike(url: URL, fileExtension: String) -> Bool {
        let resourceType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        if resourceType?.conforms(to: .text) == true {
            return true
        }
        return [
            "c", "cc", "conf", "cpp", "css", "csv", "h", "hpp", "html",
            "ini", "java", "js", "json", "log", "md", "m", "mm", "py",
            "rb", "rs", "sh", "sql", "swift", "toml", "ts", "tsx", "txt",
            "xml", "yaml", "yml",
        ].contains(fileExtension)
    }

    private func limited(_ text: String) -> String {
        guard text.count > Self.maximumExtractedCharacters else { return text }
        return String(text.prefix(Self.maximumExtractedCharacters))
            + "\n\n[Attachment truncated after \(Self.maximumExtractedCharacters) characters.]"
    }
}

// MARK: - In-memory preview cache (history / first paint)

/// NSImage cache for attachment tiles. Complements `previewThumbnailData` so
/// history messages without baked previews only decode once per process.
enum AttachmentPreviewCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 64
        return cache
    }()

    private static let lock = NSLock()

    static func image(forKey key: String) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        return cache.object(forKey: key as NSString)
    }

    static func store(_ image: NSImage, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        cache.setObject(image, forKey: key as NSString)
    }

    static func remove(forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        cache.removeObject(forKey: key as NSString)
    }
}
