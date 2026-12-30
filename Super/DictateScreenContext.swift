import AppKit
import CoreGraphics
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import ScreenText

/// Text on the user's screen at key-down, read with on-device OCR so the
/// cloud cleanup can fix misheard names and terms it can see (e.g. "Grock"
/// becomes "Groq" when "Groq" is on screen). Starts at key-down so it is
/// usually done by key-up; Super's own windows (the Dictate pill) are left
/// out of the capture.
nonisolated enum DictateScreenContext {
    /// Keeps the request small: Groq's free tier allows ~7,000 input tokens
    /// a minute, and this is roughly 1,500 of them.
    static let maximumCharacters = 6_000
    /// How long key-up waits for OCR that is still running before the
    /// cleanup goes ahead without it.
    static let releaseWaitBudget: Duration = .milliseconds(800)

    struct Snapshot: Sendable {
        let text: String
        /// Every recognized line in reading order, including duplicates.
        let recognizedLines: [String]
        var fullText: String { recognizedLines.joined(separator: "\n") }
        let lineCount: Int
        let truncated: Bool
        let captureMilliseconds: Int
        let ocrMilliseconds: Int

        init(recognizedLines: [String], captureMilliseconds: Int, ocrMilliseconds: Int) {
            self.recognizedLines = recognizedLines
            self.captureMilliseconds = captureMilliseconds
            self.ocrMilliseconds = ocrMilliseconds
            var seen = Set<String>()
            var text = ""
            var lineCount = 0
            var truncated = false
            for rawLine in recognizedLines {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, seen.insert(line).inserted else { continue }
                guard text.count + line.count + 1 <= maximumCharacters else {
                    truncated = true
                    break
                }
                text += text.isEmpty ? line : "\n" + line
                lineCount += 1
            }
            self.text = text
            self.lineCount = lineCount
            self.truncated = truncated
        }
    }

    enum CaptureError: LocalizedError {
        case permissionDenied
        case noDisplay

        var errorDescription: String? {
            switch self {
            case .permissionDenied: return "Screen Recording permission is not granted."
            case .noDisplay: return "No display to capture."
            }
        }
    }

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system prompt the first time, then System Settings.
    @discardableResult
    static func requestPermission() -> Bool { CGRequestScreenCaptureAccess() }

    private static let recognizer = TextRecognizer { DictateLog.warning("Dictate screen text: \($0)") }

    /// Loads the model in the background. It unloads after two idle minutes,
    /// but is quick to load once this has run after an update.
    static func warmUpRecognition() { recognizer.prepare() }

    /// Captures the display under the mouse pointer and reads every line of
    /// text on it.
    static func capture() async throws -> Snapshot {
        guard hasPermission else { throw CaptureError.permissionDenied }
        let startedAt = Date()
        // While the capture is on its way.
        recognizer.prepare()
        let (image, scale) = try await captureDisplayUnderPointer()
        let capturedAt = Date()
        let lines = try await recognizer.lines(in: image, pixelsPerPoint: scale)
        let ocrFinishedAt = Date()

        return Snapshot(
            recognizedLines: lines,
            captureMilliseconds: milliseconds(startedAt, capturedAt),
            ocrMilliseconds: milliseconds(capturedAt, ocrFinishedAt)
        )
    }

    private static func captureDisplayUnderPointer() async throws -> (image: CGImage, scale: CGFloat) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let pointer = await MainActor.run { NSEvent.mouseLocation }
        let (displayID, scale) = await MainActor.run { () -> (CGDirectDisplayID?, CGFloat) in
            let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
            let id = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            return (id, screen?.backingScaleFactor ?? 2)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID })
            ?? content.displays.first else {
            throw CaptureError.noDisplay
        }
        let ownBundleID = Bundle.main.bundleIdentifier
        let ownApps = content.applications.filter { $0.bundleIdentifier == ownBundleID }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        let configuration = SCStreamConfiguration()
        // Full Retina resolution: small UI text needs every pixel for
        // accurate recognition.
        configuration.width = Int(CGFloat(display.width) * scale)
        configuration.height = Int(CGFloat(display.height) * scale)
        configuration.showsCursor = false
        configuration.captureResolution = .best
        return (try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration), scale)
    }

    /// Awaits a capture started at key-down, but no longer than the release
    /// budget past key-up. A task group would not do: it waits for every
    /// child before returning, so a slow OCR held the cleanup until it
    /// finished. Here whichever comes first resumes, and a late capture
    /// finishes in the background with nobody waiting on it.
    static func awaitSnapshot(
        _ task: Task<Snapshot?, Never>
    ) async -> (snapshot: Snapshot?, waitedMilliseconds: Int) {
        let startedAt = Date()
        let snapshot: Snapshot? = await withCheckedContinuation { continuation in
            let race = FirstResult(continuation)
            let timeout = Task {
                // No timer coalescing: every late millisecond delays the paste.
                try? await Task.sleep(for: releaseWaitBudget, tolerance: .zero)
                race.resume(nil)
            }
            Task {
                let snapshot = await task.value
                timeout.cancel()
                race.resume(snapshot)
            }
        }
        return (snapshot, milliseconds(startedAt, Date()))
    }

    /// Resumes its continuation with the first value only.
    private final class FirstResult: Sendable {
        private let continuation: OSAllocatedUnfairLock<CheckedContinuation<Snapshot?, Never>?>

        init(_ continuation: CheckedContinuation<Snapshot?, Never>) {
            self.continuation = OSAllocatedUnfairLock(initialState: continuation)
        }

        func resume(_ snapshot: Snapshot?) {
            let pending = continuation.withLock { pending in
                defer { pending = nil }
                return pending
            }
            pending?.resume(returning: snapshot)
        }
    }

    private static func milliseconds(_ start: Date, _ end: Date) -> Int {
        Int((end.timeIntervalSince(start) * 1_000).rounded())
    }
}
