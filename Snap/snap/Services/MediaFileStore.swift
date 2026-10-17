//
//  MediaFileStore.swift
//  snap
//

import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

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

    /// `image` in Downloads as a `pathExtension` file (one
    /// PreviewImageEncoder writes).
    nonisolated static func writeImageToDownloads(
        _ image: CGImage,
        fileNameStem: String,
        pathExtension: String
    ) throws -> URL {
        try withWriteLock {
            let destination = availableURL(for: try validatedDirectory(directory(.downloadsDirectory))
                .appendingPathComponent(fileNameStem)
                .appendingPathExtension(pathExtension))
            try PreviewImageEncoder.write(image, to: destination)
            return destination
        }
    }

    nonisolated static func copyRecordingToDownloads(_ sourceURL: URL) throws -> URL {
        try copyRecording(sourceURL, to: directory(.downloadsDirectory))
    }

    nonisolated static func copyRecording(
        _ sourceURL: URL, to folderURL: URL, fileName: String? = nil
    ) throws -> URL {
        try withWriteLock {
            let source = sourceURL.standardizedFileURL
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw StoreError.sourceUnavailable
            }
            let folder = try validatedDirectory(folderURL)
            let destinationName = fileName ?? source.lastPathComponent
            if source.deletingLastPathComponent().resolvingSymlinksInPath()
                == folder.resolvingSymlinksInPath(), destinationName == source.lastPathComponent {
                return source
            }
            let destination = availableURL(for: folder.appendingPathComponent(destinationName))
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

    nonisolated struct PreviewOriginal: Sendable {
        let url: URL
        private let identity: Identity

        init(url: URL) throws {
            self.url = url.standardizedFileURL
            identity = try Identity(url: url)
        }

        fileprivate func validate() throws {
            guard try Identity(url: url) == identity else { throw StoreError.sourceChanged }
        }

        private struct Identity: Equatable, Sendable {
            let fileNumber: UInt64
            let size: UInt64
            let modified: Date

            init(url: URL) throws {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let fileNumber = attributes[.systemFileNumber] as? NSNumber,
                      let size = attributes[.size] as? NSNumber,
                      let modified = attributes[.modificationDate] as? Date else {
                    throw StoreError.sourceUnavailable
                }
                self.fileNumber = fileNumber.uint64Value
                self.size = size.uint64Value
                self.modified = modified
            }
        }
    }

    /// Publish a completed rename/conversion without overwriting an unrelated
    /// file. The original is removed only after the new file is safely in place.
    nonisolated static func savePreviewFile(
        _ output: URL,
        original: PreviewOriginal?,
        to folder: URL,
        fileName: String,
        keepOriginal: Bool
    ) throws -> URL {
        try withWriteLock {
            try original?.validate()
            let folder = try validatedDirectory(folder)
            let preferred = folder.appendingPathComponent(fileName).standardizedFileURL
            if let original, original.url == preferred,
               output.standardizedFileURL == original.url {
                return original.url
            }
            let destination = availableURL(for: preferred)
            try Task.checkCancellation()
            if let original, !keepOriginal, output.standardizedFileURL == original.url {
                try FileManager.default.moveItem(at: original.url, to: destination)
                return destination
            }

            let staging = folder.appendingPathComponent(".snap-save-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staging) }
            try FileManager.default.copyItem(at: output, to: staging)
            try original?.validate()
            try Task.checkCancellation()
            try FileManager.default.moveItem(at: staging, to: destination)
            if let original, !keepOriginal {
                do {
                    try original.validate()
                    try FileManager.default.removeItem(at: original.url)
                } catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
            }
            return destination
        }
    }

    /// Whether a recording still lives in Snap's own temporary or clipboard
    /// storage, rather than a folder it was saved to.
    nonisolated static func isUnsavedRecording(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return [FileManager.default.temporaryDirectory, clipboardRecordingsFolder].contains { root in
            path.hasPrefix(root.standardizedFileURL.resolvingSymlinksInPath().path + "/")
        }
    }

    /// Puts an edited recording (`output`, a finished file) in place of
    /// `original`. A saved capture is replaced where it is, its original
    /// moved to the Trash so it can be recovered; a recording not saved yet
    /// is saved to Downloads, as the preview's save button does.
    /// `stem` names the result instead of the original's name, and
    /// `pathExtension` (for a result in another format) its extension.
    /// `keepingOriginal` puts it beside the original instead, as a copy.
    nonisolated static func publishEditedRecording(
        _ output: URL,
        replacing original: URL,
        stem: String? = nil,
        pathExtension: String? = nil,
        keepingOriginal: Bool = false
    ) throws -> URL {
        try withWriteLock {
            let original = original.standardizedFileURL
            let name = (stem ?? original.deletingPathExtension().lastPathComponent) + "." + (pathExtension ?? original.pathExtension)
            if keepingOriginal {
                let folder = try validatedDirectory(original.deletingLastPathComponent())
                let destination = availableURL(for: folder.appendingPathComponent(name))
                try FileManager.default.moveItem(at: output, to: destination)
                return destination
            }
            if isUnsavedRecording(original) {
                let folder = try validatedDirectory(directory(.downloadsDirectory))
                let destination = availableURL(for: folder.appendingPathComponent(name))
                try FileManager.default.moveItem(at: output, to: destination)
                return destination
            }
            var trashed: NSURL?
            try FileManager.default.trashItem(at: original, resultingItemURL: &trashed)
            let renamed = original.deletingLastPathComponent().appendingPathComponent(name)
            let destination = renamed == original ? original : availableURL(for: renamed)
            do {
                try FileManager.default.moveItem(at: output, to: destination)
            } catch {
                // Put the original back rather than leave nothing there.
                if let trashed = trashed as URL? {
                    try? FileManager.default.moveItem(at: trashed, to: original)
                }
                throw error
            }
            return destination
        }
    }

    /// Renames a saved capture where it is, keeping its extension unless
    /// given another spelling of it (`pathExtension`); a short suffix is
    /// added if the name is taken by another file.
    nonisolated static func renameFile(_ url: URL, toStem stem: String, pathExtension: String? = nil) throws -> URL {
        try withWriteLock {
            let source = url.standardizedFileURL
            var preferred = source.deletingLastPathComponent().appendingPathComponent(stem)
            let pathExtension = pathExtension ?? source.pathExtension
            if !pathExtension.isEmpty { preferred.appendPathExtension(pathExtension) }
            guard preferred != source else { return source }
            // Only the letters' case changing: the name isn't "taken" by
            // this same file, so go through a temporary name.
            if preferred.path.lowercased() == source.path.lowercased() {
                let step = source.deletingLastPathComponent().appendingPathComponent(".snap-rename-\(UUID().uuidString)")
                try FileManager.default.moveItem(at: source, to: step)
                try FileManager.default.moveItem(at: step, to: preferred)
                return preferred
            }
            let destination = availableURL(for: preferred)
            try FileManager.default.moveItem(at: source, to: destination)
            return destination
        }
    }

    /// Writes an edited photo over its file (`stem` renames it, keeping its
    /// kind), in the file's own format when that can be written, else as a
    /// PNG; or in the format of `newExtension` (one PreviewImageEncoder
    /// writes), converting it. With `trashingOriginal` the file as it was
    /// goes to the Trash first, so the very first edit of someone's file
    /// can be got back; later saves of the same edit just overwrite it.
    /// `keepingOriginal` leaves the file as it is, writing a new one
    /// beside it (named `stem`) instead.
    nonisolated static func replaceImage(
        at url: URL,
        with image: CGImage,
        stem: String? = nil,
        pathExtension newExtension: String? = nil,
        trashingOriginal: Bool,
        keepingOriginal: Bool = false
    ) throws -> URL {
        try withWriteLock {
            let source = url.standardizedFileURL
            let folder = source.deletingLastPathComponent()
            let writable = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
            var type = UTType(filenameExtension: source.pathExtension)
            var pathExtension = newExtension ?? source.pathExtension
            if newExtension == nil, type.map({ !writable.contains($0.identifier) }) ?? true {
                type = .png
                pathExtension = "png"
            }
            var destination = folder
                .appendingPathComponent(stem ?? source.deletingPathExtension().lastPathComponent)
                .appendingPathExtension(pathExtension)
            if destination != source || keepingOriginal, FileManager.default.fileExists(atPath: destination.path) {
                destination = availableURL(for: destination)
            }
            var staging = folder.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).saving")
            if newExtension != nil {
                // Written as the preview's rename writes it (flattened for
                // formats without transparency), by its extension.
                staging.appendPathExtension(pathExtension)
                do {
                    try PreviewImageEncoder.write(image, to: staging)
                } catch {
                    try? FileManager.default.removeItem(at: staging)
                    throw error
                }
            } else {
                try encoded(image, as: type ?? .png).write(to: staging, options: .atomic)
            }
            do {
                if keepingOriginal {
                    // A copy: the file it came from stays.
                } else if trashingOriginal, FileManager.default.fileExists(atPath: source.path) {
                    var trashed: NSURL?
                    try FileManager.default.trashItem(at: source, resultingItemURL: &trashed)
                } else if destination != source {
                    try? FileManager.default.removeItem(at: source)
                }
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: staging)
                } else {
                    try FileManager.default.moveItem(at: staging, to: destination)
                }
            } catch {
                try? FileManager.default.removeItem(at: staging)
                throw error
            }
            return destination
        }
    }

    /// `image` in the format of `type` (JPEGs at high quality).
    private nonisolated static func encoded(_ image: CGImage, as type: UTType) throws -> Data {
        guard type != .png else { return try pngData(image) }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil) else {
            return try pngData(image)
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw StoreError.imageEncodingFailed }
        return data as Data
    }

    /// A name for a copy of `stem` in `folder` that no file there has yet,
    /// as Finder names duplicates: "Name copy", then "Name copy 2", and on.
    nonisolated static func copyStem(of stem: String, pathExtension: String, in folder: URL) -> String {
        var number = 1
        while true {
            let candidate = number == 1 ? "\(stem) copy" : "\(stem) copy \(number)"
            var url = folder.appendingPathComponent(candidate)
            if !pathExtension.isEmpty { url.appendPathExtension(pathExtension) }
            if !FileManager.default.fileExists(atPath: url.path) { return candidate }
            number += 1
        }
    }

    /// A copy of a recording that isn't saved yet, in Downloads under `stem`.
    nonisolated static func copyRecordingToDownloads(_ sourceURL: URL, stem: String) throws -> URL {
        let name = sourceURL.pathExtension.isEmpty ? stem : stem + "." + sourceURL.pathExtension
        return try copyRecording(sourceURL, to: directory(.downloadsDirectory), fileName: name)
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
        case sourceChanged

        var errorDescription: String? {
            switch self {
            case .directoryUnavailable: return "The destination directory is unavailable"
            case .imageEncodingFailed: return "Could not encode the image"
            case .sourceUnavailable: return "The recording is no longer available"
            case .sourceChanged: return "The original capture changed while it was being saved"
            }
        }
    }
}
