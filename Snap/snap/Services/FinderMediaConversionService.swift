//
//  FinderMediaConversionService.swift
//  snap
//
//  Creates a format-converted copy beside a media file selected in Finder.
//

import AVFoundation
import Foundation

nonisolated enum FinderMediaConversionService {
    enum MediaKind: Sendable {
        case video
        case audio
        case image
    }

    enum Format: String, CaseIterable, Sendable {
        case mp4
        case mov
        case m4v
        case gif
        case webm
        case mp3
        case wav
        case m4a
        case aac
        case flac
        case aiff
        case jpg
        case png
        case heic
        case avif
        case webp
        case jxl
        case tiff

        var kind: MediaKind {
            switch self {
            case .mp4, .mov, .m4v, .gif, .webm:
                return .video
            case .mp3, .wav, .m4a, .aac, .flac, .aiff:
                return .audio
            case .jpg, .png, .heic, .avif, .webp, .jxl, .tiff:
                return .image
            }
        }

        var displayName: String { ".\(rawValue)" }

        var imageTarget: FinderImageConversionService.Target? {
            FinderImageConversionService.Target(rawValue: rawValue)
        }
    }

    struct Outcome: Sendable {
        let sourceURL: URL
        let convertedURL: URL
    }

    private static let videoSourceExtensions: Set<String> = [
        "mp4", "mov", "m4v", "gif", "webm", "mkv", "avi",
    ]
    private static let audioSourceExtensions: Set<String> = [
        "mp3", "wav", "wave", "m4a", "aac", "flac", "aiff", "aif",
        "caf", "ogg", "oga", "opus", "wma",
    ]
    /// Photos macOS can read. (GIFs count as video: they're animations.)
    private static let imageSourceExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tif", "tiff", "bmp", "webp", "avif", "jxl",
    ]

    /// One name for formats with two spellings, so .jpeg isn't offered .jpg.
    private static func canonicalExtension(_ pathExtension: String) -> String {
        switch pathExtension.lowercased() {
        case "jpeg": return "jpg"
        case "tif": return "tiff"
        case "heif": return "heic"
        case let other: return other
        }
    }

    static func kind(for sourceURL: URL) -> MediaKind? {
        let pathExtension = sourceURL.pathExtension.lowercased()
        if videoSourceExtensions.contains(pathExtension) {
            return .video
        }
        if audioSourceExtensions.contains(pathExtension) {
            return .audio
        }
        if imageSourceExtensions.contains(pathExtension) {
            return .image
        }
        return nil
    }

    static func targetFormats(for sourceURL: URL) -> [Format] {
        guard let kind = kind(for: sourceURL) else { return [] }
        let sourceExtension = canonicalExtension(sourceURL.pathExtension)
        return Format.allCases.filter {
            let compatible = $0.kind == kind || (kind == .video && $0.kind == .audio)
            return compatible && $0.rawValue != sourceExtension
        }
    }

    /// Whether a source can become the target format. Unlike
    /// `targetFormats(for:)` this allows re-encoding into the source's own
    /// format, which custom conversions use to change quality or resolution.
    static func isTarget(_ format: Format, compatibleWith sourceURL: URL) -> Bool {
        guard let sourceKind = kind(for: sourceURL) else { return false }
        return format.kind == sourceKind
            || (sourceKind == .video && format.kind == .audio)
    }

    /// Cancelled, it stops at once and leaves no part of the copy.
    static func convertCopy(
        sourceURL: URL,
        to targetFormat: Format,
        options: FinderConversionOptions? = nil
    ) async throws -> Outcome {
        let source = sourceURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: source.path),
              let sourceKind = kind(for: source) else {
            throw ConversionError.unsupportedSourceFormat
        }
        let extractsAudio = sourceKind == .video && targetFormat.kind == .audio
        guard sourceKind == targetFormat.kind || extractsAudio else {
            throw ConversionError.incompatibleTargetFormat
        }
        if options == nil {
            guard canonicalExtension(source.pathExtension) != targetFormat.rawValue else {
                throw ConversionError.sameFormat
            }
        }

        let destination = try MediaFileStore.availableRecordingURL(
            beside: source,
            pathExtension: targetFormat.rawValue
        )
        if let imageTarget = targetFormat.imageTarget {
            try await Task.detached(priority: .userInitiated) {
                try FinderImageConversionService.convert(
                    sourceURL: source,
                    to: imageTarget,
                    destinationURL: destination
                )
            }.value
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: destination)
                throw CancellationError()
            }
            return Outcome(sourceURL: source, convertedURL: destination)
        }

        let ffmpegExecutableURL = ffmpegURL
        let conversionDestination: URL
        if targetFormat == .gif, ffmpegExecutableURL != nil {
            conversionDestination = destination
                .deletingLastPathComponent()
                .appendingPathComponent(
                    ".snap-\(UUID().uuidString).\(targetFormat.rawValue)"
                )
        } else {
            conversionDestination = destination
        }

        var didFinish = false
        defer {
            if !didFinish {
                try? FileManager.default.removeItem(at: conversionDestination)
            }
        }

        if let ffmpegExecutableURL {
            try await runFFmpeg(
                executableURL: ffmpegExecutableURL,
                sourceURL: source,
                destinationURL: conversionDestination,
                targetFormat: targetFormat,
                framesPerSecond: options?.framesPerSecond
                    ?? FinderGIFConversionSettings.defaultFramesPerSecond,
                options: options
            )
        } else {
            try await convertWithSystemFrameworks(
                sourceURL: source,
                destinationURL: conversionDestination,
                targetFormat: targetFormat,
                framesPerSecond: options?.framesPerSecond ?? GIFFrameRatePolicy.defaultFramesPerSecond,
                options: options
            )
        }

        try Task.checkCancellation()
        if conversionDestination != destination {
            try FileManager.default.moveItem(
                at: conversionDestination,
                to: destination
            )
        }

        didFinish = true
        return Outcome(sourceURL: source, convertedURL: destination)
    }

    /// FFmpeg, if installed: it converts more (and to .mp3 at all).
    static var ffmpegURL: URL? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
            "/opt/local/bin/ffmpeg",
        ]
        return candidates.first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }).map(URL.init(fileURLWithPath:))
    }

    private static func runFFmpeg(
        executableURL: URL,
        sourceURL: URL,
        destinationURL: URL,
        targetFormat: Format,
        framesPerSecond: Int,
        options: FinderConversionOptions?
    ) async throws {
        if targetFormat == .gif {
            try await runProcess(
                executableURL: executableURL,
                arguments: FinderGIFConversionSettings.ffmpegArguments(
                    sourcePath: sourceURL.path,
                    destinationPath: destinationURL.path,
                    framesPerSecond: framesPerSecond,
                    options: options
                ),
                failure: ConversionError.ffmpegFailed
            )
            return
        }

        var arguments = [
            "-nostdin",
            "-hide_banner",
            "-loglevel", "error",
            "-i", sourceURL.path,
            "-map_metadata", "0",
        ]

        switch targetFormat {
        case .mp4, .mov, .m4v:
            let padFilter = "pad=ceil(iw/2)*2:ceil(ih/2)*2"
            if let scaleFilter = options?.scaleFilter {
                arguments += ["-vf", "\(scaleFilter),\(padFilter)"]
            } else {
                arguments += ["-vf", padFilter]
            }
            if let options {
                arguments += ["-b:v", "\(options.videoBitrateKbps)k"]
            }
            arguments += [
                "-map", "0:v:0",
                "-map", "0:a?",
                "-c:v", "h264_videotoolbox",
                "-allow_sw", "1",
                "-c:a", "aac",
                "-b:a", options.map { "\($0.audioBitrateKbps)k" } ?? "192k",
                "-movflags", "+faststart",
            ]
        case .gif:
            assertionFailure("GIF conversion should use its dedicated arguments")
        case .webm:
            if let scaleFilter = options?.scaleFilter {
                arguments += ["-vf", scaleFilter]
            }
            arguments += [
                "-map", "0:v:0",
                "-map", "0:a?",
                "-c:v", "libvpx-vp9",
                "-crf", options.map { "\($0.webmConstantRateFactor)" } ?? "30",
                "-b:v", "0",
                "-c:a", "libopus",
                "-b:a", options.map { "\($0.audioBitrateKbps)k" } ?? "128k",
            ]
        case .mp3:
            arguments += [
                "-vn",
                "-c:a", "libmp3lame",
                "-q:a", options.map { "\($0.mp3Quality)" } ?? "2",
            ]
        case .wav:
            arguments += ["-vn", "-c:a", "pcm_s16le"]
        case .m4a, .aac:
            arguments += [
                "-vn",
                "-c:a", "aac",
                "-b:a", options.map { "\($0.audioBitrateKbps)k" } ?? "256k",
            ]
        case .flac:
            arguments += ["-vn", "-c:a", "flac"]
        case .aiff:
            arguments += ["-vn", "-c:a", "pcm_s16be"]
        case .jpg, .png, .heic, .avif, .webp, .jxl, .tiff:
            throw ConversionError.unsupportedConversion
        }

        arguments += ["-n", destinationURL.path]
        try await runProcess(
            executableURL: executableURL,
            arguments: arguments,
            failure: ConversionError.ffmpegFailed
        )
    }

    private static func convertWithSystemFrameworks(
        sourceURL: URL,
        destinationURL: URL,
        targetFormat: Format,
        framesPerSecond: Int,
        options: FinderConversionOptions?
    ) async throws {
        switch targetFormat {
        case .jpg, .png, .heic, .avif, .webp, .jxl, .tiff:
            throw ConversionError.unsupportedConversion
        case .gif:
            _ = try await GIFRecordingExporter.convert(
                mp4URL: sourceURL,
                framesPerSecond: framesPerSecond,
                destinationURL: destinationURL
            )
        case .mp4, .mov, .m4v:
            if sourceURL.pathExtension.lowercased() == "gif" {
                _ = try await GIFToMovieRecordingExporter.convert(
                    gifURL: sourceURL,
                    destinationURL: destinationURL,
                    fileType: targetFormat.avFileType
                )
            } else {
                try await exportMovie(
                    sourceURL: sourceURL,
                    destinationURL: destinationURL,
                    fileType: targetFormat.avFileType,
                    presetName: exportPresetName(forMaxHeight: options?.maxHeight)
                )
            }
        case .webm:
            throw ConversionError.ffmpegRequired(targetFormat)
        case .mp3:
            throw ConversionError.ffmpegRequired(targetFormat)
        case .wav, .m4a, .aac, .flac, .aiff:
            try await runAFConvert(
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                targetFormat: targetFormat,
                options: options
            )
        }
    }

    private static func exportPresetName(forMaxHeight maxHeight: Int?) -> String {
        switch maxHeight {
        case .some(let height) where height <= 480:
            return AVAssetExportPreset640x480
        case .some(let height) where height <= 720:
            return AVAssetExportPreset1280x720
        case .some(let height) where height <= 1080:
            return AVAssetExportPreset1920x1080
        default:
            return AVAssetExportPresetHighestQuality
        }
    }

    private static func exportMovie(
        sourceURL: URL,
        destinationURL: URL,
        fileType: AVFileType,
        presetName: String = AVAssetExportPresetHighestQuality
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let exporter = AVAssetExportSession(
            asset: asset,
            presetName: presetName
        ), exporter.supportedFileTypes.contains(fileType) else {
            throw ConversionError.unsupportedConversion
        }
        try await exporter.export(to: destinationURL, as: fileType)
    }

    private static func runAFConvert(
        sourceURL: URL,
        destinationURL: URL,
        targetFormat: Format,
        options: FinderConversionOptions?
    ) async throws {
        let encoding: (file: String, data: String)
        switch targetFormat {
        case .wav:
            encoding = ("WAVE", "LEI16")
        case .m4a:
            encoding = ("m4af", "aac")
        case .aac:
            encoding = ("adts", "aac")
        case .flac:
            encoding = ("flac", "flac")
        case .aiff:
            encoding = ("AIFF", "BEI16")
        default:
            throw ConversionError.unsupportedConversion
        }

        var arguments = [
            sourceURL.path,
            destinationURL.path,
            "-f", encoding.file,
            "-d", encoding.data,
        ]
        if targetFormat == .m4a || targetFormat == .aac,
           let options {
            arguments += ["-b", String(options.audioBitrateKbps * 1000)]
        }

        try await runProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/afconvert"),
            arguments: arguments,
            failure: ConversionError.afconvertFailed
        )
    }

    private static func runProcess(
        executableURL: URL,
        arguments: [String],
        failure: @escaping @Sendable (String?) -> ConversionError
    ) async throws {
        let process = CancellableProcess()
        let errorPipe = Pipe()
        process.process.executableURL = executableURL
        process.process.arguments = arguments
        process.process.standardOutput = FileHandle.nullDevice
        process.process.standardError = errorPipe
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                do {
                    try process.run()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw failure(error.localizedDescription)
                }
                let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
                process.process.waitUntilExit()
                guard process.process.terminationStatus == 0 else {
                    let detail = String(data: errorData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    throw failure(detail?.isEmpty == false ? detail : nil)
                }
            }.value
        } onCancel: {
            process.cancel()
        }
        try Task.checkCancellation()
    }

    /// A process that can be cancelled from another thread, before or after
    /// it has started.
    private nonisolated final class CancellableProcess: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var isCancelled = false

        func run() throws {
            try lock.withLock {
                guard !isCancelled else { throw CancellationError() }
                try process.run()
            }
        }

        /// Killed rather than asked to stop: FFmpeg would first finish off
        /// the part it has written, which is thrown away.
        func cancel() {
            lock.withLock {
                isCancelled = true
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }

    enum ConversionError: LocalizedError {
        case unsupportedSourceFormat
        case incompatibleTargetFormat
        case sameFormat
        case unsupportedConversion
        case ffmpegRequired(Format)
        case ffmpegFailed(String?)
        case afconvertFailed(String?)

        var errorDescription: String? {
            switch self {
            case .unsupportedSourceFormat:
                return "This media file type is not supported."
            case .incompatibleTargetFormat:
                return "That output format does not match the media type."
            case .sameFormat:
                return "The file is already in that format."
            case .unsupportedConversion:
                return "macOS could not convert this file to the selected format."
            case .ffmpegRequired(let format):
                return "Converting to \(format.displayName) requires FFmpeg."
            case .ffmpegFailed(let detail):
                return detail ?? "FFmpeg could not convert the file."
            case .afconvertFailed(let detail):
                return detail ?? "macOS could not convert the audio file."
            }
        }
    }
}

private extension FinderMediaConversionService.Format {
    var avFileType: AVFileType {
        switch self {
        case .mp4: return .mp4
        case .mov: return .mov
        case .m4v: return .m4v
        default: return .mp4
        }
    }
}
