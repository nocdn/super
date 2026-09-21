import CoreGraphics
import Foundation
import ImageIO

nonisolated enum PreviewSaveService {
    enum Source: Sendable {
        case image(CGImage)
        case recording(URL)

        var supportedExtensions: Set<String> {
            switch self {
            case .image: return PreviewImageEncoder.supportedExtensions
            case .recording: return ["mp4", "mov", "m4v", "gif"]
            }
        }
    }

    static func save(
        _ source: Source,
        request: PreviewSaveRequest,
        framesPerSecond: Int,
        to folder: URL,
        savedFileURL: URL? = nil,
        keepOriginalOnRename: Bool = false,
        keepOriginalOnConversion: Bool = false
    ) async throws -> URL {
        let sourceURL: URL?
        switch source {
        case .image: sourceURL = savedFileURL
        case .recording(let url): sourceURL = savedFileURL ?? url
        }
        let original = try sourceURL.map { try MediaFileStore.PreviewOriginal(url: $0) }
        let changesFormat = request.changesFormat(from: sourceURL?.pathExtension ?? "png")
        let keepOriginal = changesFormat ? keepOriginalOnConversion : keepOriginalOnRename
        if !changesFormat, let original {
            return try MediaFileStore.savePreviewFile(
                original.url, original: original, to: folder,
                fileName: request.fileName, keepOriginal: keepOriginal
            )
        }
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snap-Rename-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let output: URL
        switch source {
        case .image(let image):
            output = scratch.appendingPathComponent(request.fileName)
            let pixels: CGImage
            if let sourceURL {
                guard let data = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
                      let decoded = CGImageSourceCreateImageAtIndex(data, 0, nil) else {
                    throw PreviewImageEncoder.EncodingError.failed
                }
                pixels = decoded
            } else {
                pixels = image
            }
            try PreviewImageEncoder.write(pixels, to: output)
        case .recording(let recordingURL):
            let sourceURL = sourceURL ?? recordingURL
            if sourceURL.pathExtension.lowercased() == request.pathExtension {
                output = sourceURL
            } else {
                // Convert a private copy; publication and original-file cleanup
                // happen together only after encoding succeeds.
                let copy = scratch.appendingPathComponent(sourceURL.lastPathComponent)
                try FileManager.default.copyItem(at: sourceURL, to: copy)
                guard let format = FinderMediaConversionService.Format(rawValue: request.pathExtension) else {
                    throw PreviewSaveRequest.ValidationError.invalidExtension
                }
                output = try await FinderMediaConversionService.convertCopy(
                    sourceURL: copy, to: format, framesPerSecond: framesPerSecond
                ).convertedURL
            }
        }
        try Task.checkCancellation()
        return try MediaFileStore.savePreviewFile(
            output, original: original, to: folder, fileName: request.fileName,
            keepOriginal: keepOriginal
        )
    }
}
