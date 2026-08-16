//
//  MediaFileStore.swift
//  snap
//

import AppKit
import Foundation

enum MediaFileStore {
    private nonisolated static let writeLock = NSLock()

    nonisolated static func recordingTemporaryURL(
        operationID: UUID,
        fileNameStem: String
    ) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnapRecordings", isDirectory: true)
            .appendingPathComponent(operationID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(fileNameStem).appendingPathExtension("mp4")
    }

    nonisolated static func moveRecordingToDownloads(_ source: URL) throws -> URL {
        try moveRecording(source, to: directory(.downloadsDirectory))
    }

    nonisolated static func moveRecording(_ source: URL, to folder: URL) throws -> URL {
        try withWriteLock {
            let folder = try validatedDirectory(folder)
            let destination = availableURL(for: folder.appendingPathComponent(source.lastPathComponent))
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }
    }

    nonisolated static func promoteRecordingForClipboard(_ source: URL) throws -> URL {
        try withWriteLock {
            let folder = clipboardRecordingsFolder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let destination = availableURL(for: folder.appendingPathComponent(source.lastPathComponent))
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }
    }

    nonisolated static func removeFile(at url: URL) {
        withWriteLock {
            try? FileManager.default.removeItem(at: url)
        }
    }

    nonisolated static func temporaryPNG(
        _ image: CGImage,
        fileNameStem: String
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("Snap-Preview", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = availableURL(for: directory
            .appendingPathComponent(fileNameStem)
            .appendingPathExtension("png")
        )
        try pngData(image).write(to: destination, options: .atomic)
        return destination
    }

    nonisolated static func writePNGToDownloads(
        _ image: CGImage,
        fileNameStem: String
    ) throws -> URL {
        try writePNG(
            image,
            to: directory(.downloadsDirectory),
            fileNameStem: fileNameStem
        )
    }

    nonisolated static func writePNG(
        _ image: CGImage,
        to folder: URL,
        fileNameStem: String
    ) throws -> URL {
        try withWriteLock {
            let preferred = try validatedDirectory(folder)
                .appendingPathComponent(fileNameStem)
                .appendingPathExtension("png")
            let destination = availableURL(for: preferred)
            try pngData(image).write(to: destination, options: .atomic)
            return destination
        }
    }

    nonisolated static func copyRecordingToDownloads(_ sourceURL: URL) throws -> URL {
        try copyRecording(sourceURL, to: directory(.downloadsDirectory))
    }

    nonisolated static func copyRecording(_ sourceURL: URL, to folderURL: URL) throws -> URL {
        try withWriteLock {
            let source = sourceURL.standardizedFileURL
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw StoreError.sourceUnavailable
            }
            let folder = try validatedDirectory(folderURL)
            if source.deletingLastPathComponent().resolvingSymlinksInPath()
                == folder.resolvingSymlinksInPath() {
                return source
            }
            let destination = availableURL(for: folder.appendingPathComponent(source.lastPathComponent))
            let staging = folder.appendingPathComponent(
                ".\(destination.lastPathComponent).\(UUID().uuidString).download"
            )
            do {
                try FileManager.default.copyItem(at: source, to: staging)
                try FileManager.default.moveItem(at: staging, to: destination)
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
            return destination
        }
    }

    nonisolated static func availableRecordingURL(
        beside sourceURL: URL,
        pathExtension: String
    ) throws -> URL {
        try withWriteLock {
            let folder = try validatedDirectory(
                sourceURL.deletingLastPathComponent()
            )
            let preferred = folder
                .appendingPathComponent(
                    sourceURL.deletingPathExtension().lastPathComponent
                )
                .appendingPathExtension(pathExtension)
            return availableURL(for: preferred)
        }
    }

    nonisolated static func copyRecordingForClipboard(_ sourceURL: URL) throws -> URL {
        let folder = clipboardRecordingsFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try copyRecording(sourceURL, to: folder)
    }

    @MainActor
    static func writePNG(
        _ image: NSImage,
        to searchDirectory: FileManager.SearchPathDirectory,
        fileNameStem: String
    ) throws -> URL {
        let preferred = try directory(searchDirectory)
            .appendingPathComponent(fileNameStem)
            .appendingPathExtension("png")
        let destination = availableURL(for: preferred)
        guard let cgImage = image.cgImage(
            forProposedRect: nil,
            context: nil,
            hints: nil
        ) else {
            throw StoreError.imageEncodingFailed
        }
        try pngData(cgImage).write(to: destination, options: .atomic)
        return destination
    }

    private nonisolated static func directory(_ directory: FileManager.SearchPathDirectory) throws -> URL {
        guard let url = FileManager.default.urls(for: directory, in: .userDomainMask).first else {
            throw StoreError.directoryUnavailable
        }
        return url
    }

    private nonisolated static func validatedDirectory(_ url: URL) throws -> URL {
        var isDirectory: ObjCBool = false
        let standardized = url.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw StoreError.directoryUnavailable
        }
        return standardized
    }

    private nonisolated static var clipboardRecordingsFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("SnapClipboard", isDirectory: true)
            ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("SnapClipboard", isDirectory: true)
    }

    private nonisolated static func availableURL(for preferred: URL) -> URL {
        guard FileManager.default.fileExists(atPath: preferred.path) else { return preferred }
        let stem = preferred.deletingPathExtension().lastPathComponent
        let pathExtension = preferred.pathExtension
        let unique = preferred.deletingLastPathComponent()
            .appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6))")
        return pathExtension.isEmpty ? unique : unique.appendingPathExtension(pathExtension)
    }

    private nonisolated static func pngData(_ image: CGImage) throws -> Data {
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw StoreError.imageEncodingFailed
        }
        return data
    }

    private nonisolated static func withWriteLock<T>(_ body: () throws -> T) rethrows -> T {
        writeLock.lock()
        defer { writeLock.unlock() }
        return try body()
    }

    enum StoreError: LocalizedError {
        case directoryUnavailable
        case imageEncodingFailed
        case sourceUnavailable

        var errorDescription: String? {
            switch self {
            case .directoryUnavailable: return "The destination directory is unavailable"
            case .imageEncodingFailed: return "Could not encode the image"
            case .sourceUnavailable: return "The recording is no longer available"
            }
        }
    }
}
