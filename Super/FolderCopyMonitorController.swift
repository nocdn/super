import AppKit
import CoreServices
import Foundation
import UniformTypeIdentifiers

/// Watches a user-selected folder for newly added files using the native,
/// event-driven FSEvents API. When a new file appears and finishes writing, its
/// contents are copied to the clipboard and the file is moved to the Trash.
///
/// FSEvents is Apple's recommended, resource-efficient way to monitor a
/// directory: it is push-based (no polling, no battery/SSD cost while idle) and
/// reports the exact paths that changed when created with the file-events flag.
final class FolderCopyMonitorController {
    /// Files larger than this are skipped (left in place, not trashed) to avoid
    /// loading huge files into memory for the clipboard.
    private static let maximumClipboardFileSize = 512 * 1024 * 1024

    private let queue = DispatchQueue(label: "com.super.folderCopyMonitor")
    private var stream: FSEventStreamRef?
    private(set) var watchedFolder: URL?

    /// Paths currently being waited on until they stop changing (still writing).
    private var stabilizingPaths: Set<String> = []

    init() {
        SuperLog.info("FolderCopyMonitorController initialized")
    }

    // MARK: - Folder selection

    /// Presents a native folder picker. Returns the chosen folder, or nil if the
    /// user cancelled. Must be called on the main thread.
    func promptForFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Watch"
        panel.message = "Choose a folder to monitor. New files added to it will be copied to the clipboard and moved to the Trash."

        NSApp.activate(ignoringOtherApps: true)
        let response = panel.runModal()

        guard response == .OK, let url = panel.url else {
            SuperLog.info("folder copy monitor folder picker cancelled")
            return nil
        }

        SuperLog.info("folder copy monitor folder picker selected; path=\(url.path)")
        return url
    }

    // MARK: - Watching lifecycle

    func startWatching(_ folder: URL) {
        stopWatching()

        let standardizedFolder = folder.standardizedFileURL
        watchedFolder = standardizedFolder

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let flags = UInt32(
            kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            folderCopyMonitorEventCallback,
            &context,
            [standardizedFolder.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.2,
            flags
        ) else {
            SuperLog.error("could not create FSEventStream for folder copy monitor; path=\(standardizedFolder.path)")
            watchedFolder = nil
            return
        }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)

        SuperLog.info("folder copy monitor started watching; path=\(standardizedFolder.path)")
    }

    func stopWatching() {
        guard let stream else {
            return
        }

        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil

        queue.async { [weak self] in
            self?.stabilizingPaths.removeAll()
        }

        SuperLog.info("folder copy monitor stopped watching; path=\(watchedFolder?.path ?? "unknown")")
        watchedFolder = nil
    }

    // MARK: - Event handling (runs on `queue`)

    fileprivate func handleEvents(paths: [String], flags: UnsafePointer<FSEventStreamEventFlags>, count: Int) {
        for index in 0..<count {
            handleEvent(path: paths[index], flags: flags[index])
        }
    }

    private func handleEvent(path: String, flags: FSEventStreamEventFlags) {
        guard let watchedFolder else {
            return
        }

        // Only react to regular files (ignore directory-level events).
        guard flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 else {
            return
        }

        // A file is "added" when it is created or moved/renamed into the folder.
        // ItemModified is included because freshly created files keep emitting
        // modify events while they are still being written.
        let isAddition = flags & UInt32(kFSEventStreamEventFlagItemCreated) != 0
            || flags & UInt32(kFSEventStreamEventFlagItemRenamed) != 0
            || flags & UInt32(kFSEventStreamEventFlagItemModified) != 0
        guard isAddition else {
            return
        }

        let url = URL(fileURLWithPath: path)

        // Only handle files directly inside the watched folder (not subfolders).
        guard url.deletingLastPathComponent().standardizedFileURL.path == watchedFolder.path else {
            return
        }

        // Skip hidden/temporary files (e.g. ".DS_Store", screenshot temp files).
        // The final file gets its own rename event once it is in place.
        guard !url.lastPathComponent.hasPrefix(".") else {
            return
        }

        scheduleStabilityCheck(for: url)
    }

    // MARK: - Wait until a file finishes writing

    private func scheduleStabilityCheck(for url: URL) {
        guard !stabilizingPaths.contains(url.path) else {
            return
        }

        stabilizingPaths.insert(url.path)
        SuperLog.info("folder copy monitor detected new file; waiting for it to finish writing; path=\(url.path)")
        pollStability(for: url, lastSize: -1, stableCount: 0, attempt: 0)
    }

    private func pollStability(for url: URL, lastSize: Int, stableCount: Int, attempt: Int) {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false

        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            // File disappeared (e.g. moved out again) before it stabilized.
            stabilizingPaths.remove(url.path)
            return
        }

        let currentSize = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil ?? -1

        var nextStableCount = stableCount
        if currentSize > 0 && currentSize == lastSize {
            nextStableCount += 1
        } else {
            nextStableCount = 0
        }

        // Two consecutive identical, non-zero size readings (~0.6s apart) means
        // the file is no longer being written.
        if nextStableCount >= 2 {
            stabilizingPaths.remove(url.path)
            process(url)
            return
        }

        guard attempt < 200 else {
            stabilizingPaths.remove(url.path)
            SuperLog.error("folder copy monitor gave up waiting for file to stabilize; path=\(url.path)")
            return
        }

        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pollStability(for: url, lastSize: currentSize, stableCount: nextStableCount, attempt: attempt + 1)
        }
    }

    // MARK: - Copy to clipboard, then trash

    private func process(_ url: URL) {
        SuperLog.info("folder copy monitor processing file; path=\(url.path)")

        let fileManager = FileManager.default
        let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil ?? 0

        guard size <= Self.maximumClipboardFileSize else {
            SuperLog.error("folder copy monitor skipping file larger than clipboard limit; size=\(size); path=\(url.path)")
            return
        }

        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: url.pathExtension)
            ?? .data

        SuperLog.info("folder copy monitor inspecting file; path=\(url.path); size=\(size); detectedUTI=\(type.identifier); conformsToImage=\(type.conforms(to: .image)); conformsToText=\(type.conforms(to: .text)); conformsToMovie=\(type.conforms(to: .movie)); conformsToAudiovisual=\(type.conforms(to: .audiovisualContent))")

        // Images: copy the actual image content so it can be pasted inline into
        // editors, then move the original to Trash.
        if type.conforms(to: .image), let image = NSImage(contentsOf: url) {
            SuperLog.info("folder copy monitor branch=image; path=\(url.path)")
            if writeToPasteboard(types: ["image"], { $0.writeObjects([image]) }) {
                moveToTrash(url)
            } else {
                SuperLog.error("folder copy monitor could not write image to clipboard; leaving it in place; path=\(url.path)")
            }
            return
        }

        // Text: copy the characters, then move the original to Trash.
        if type.conforms(to: .text),
           let data = try? Data(contentsOf: url),
           let string = String(data: data, encoding: .utf8) {
            SuperLog.info("folder copy monitor branch=text; path=\(url.path); characterCount=\(string.count)")
            if writeToPasteboard(types: ["text"], { $0.writeObjects([string as NSString]) }) {
                moveToTrash(url)
            } else {
                SuperLog.error("folder copy monitor could not write text to clipboard; leaving it in place; path=\(url.path)")
            }
            return
        }

        // Everything else (video, audio, arbitrary files): the only pasteboard
        // representation that carries the real filename is a file URL, so move
        // the file to Trash first and put the trashed file's URL on the
        // clipboard. Pasting then recreates the file with its correct name
        // instead of "Untitled". This is lazy/efficient: the bytes are not held
        // in pasteboard memory.
        SuperLog.info("folder copy monitor branch=file; path=\(url.path); fileName=\(url.lastPathComponent)")
        guard let trashedURL = moveToTrash(url) else {
            SuperLog.error("folder copy monitor could not move file to Trash; leaving it in place and not copying; path=\(url.path)")
            return
        }

        if writeToPasteboard(types: ["fileURL"], { $0.writeObjects([trashedURL as NSURL]) }) {
            SuperLog.info("folder copy monitor copied trashed file URL to clipboard; trashedPath=\(trashedURL.path)")
        } else {
            SuperLog.error("folder copy monitor moved file to Trash but could not write its URL to clipboard; trashedPath=\(trashedURL.path)")
        }
    }

    private func writeToPasteboard(types description: [String], _ write: (NSPasteboard) -> Bool) -> Bool {
        DispatchQueue.main.sync {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let result = write(pasteboard)
            SuperLog.info("folder copy monitor wrote to pasteboard; branch=\(description.joined(separator: ",")); success=\(result); pasteboardTypes=\(pasteboard.types?.map { $0.rawValue }.joined(separator: ", ") ?? "none")")
            return result
        }
    }

    /// Moves the item to the Trash and returns the resulting URL inside the
    /// Trash (or nil if the move failed).
    @discardableResult
    private func moveToTrash(_ url: URL) -> URL? {
        do {
            var resultingURL: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &resultingURL)
            SuperLog.info("folder copy monitor moved file to Trash; path=\(url.path); trashedPath=\(resultingURL?.path ?? "unknown")")
            return resultingURL as URL?
        } catch {
            SuperLog.error("folder copy monitor could not move file to Trash; path=\(url.path)", error: error)
            return nil
        }
    }
}

private func folderCopyMonitorEventCallback(
    streamRef: ConstFSEventStreamRef,
    clientCallBackInfo: UnsafeMutableRawPointer?,
    numEvents: Int,
    eventPaths: UnsafeMutableRawPointer,
    eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let clientCallBackInfo else {
        return
    }

    let controller = Unmanaged<FolderCopyMonitorController>
        .fromOpaque(clientCallBackInfo)
        .takeUnretainedValue()

    guard let paths = Unmanaged<CFArray>
        .fromOpaque(eventPaths)
        .takeUnretainedValue() as? [String] else {
        return
    }

    controller.handleEvents(paths: paths, flags: eventFlags, count: numEvents)
}
