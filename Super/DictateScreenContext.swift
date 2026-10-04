import AppKit
import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit
import Vision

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
        let lineCount: Int
        let truncated: Bool
        let captureMilliseconds: Int
        let ocrMilliseconds: Int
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

    /// Captures the display under the mouse pointer and reads every line of
    /// text on it with Vision's accurate recognizer.
    static func capture() async throws -> Snapshot {
        guard hasPermission else { throw CaptureError.permissionDenied }
        let startedAt = Date()
        let image = try await captureDisplayUnderPointer()
        let capturedAt = Date()
        let lines = try recognizeLines(in: image)
        let ocrFinishedAt = Date()

        var seen = Set<String>()
        var text = ""
        var lineCount = 0
        var truncated = false
        for line in lines where seen.insert(line).inserted {
            guard text.count + line.count + 1 <= maximumCharacters else {
                truncated = true
                break
            }
            text += text.isEmpty ? line : "\n" + line
            lineCount += 1
        }
        return Snapshot(
            text: text,
            lineCount: lineCount,
            truncated: truncated,
            captureMilliseconds: milliseconds(startedAt, capturedAt),
            ocrMilliseconds: milliseconds(capturedAt, ocrFinishedAt)
        )
    }

    private static func captureDisplayUnderPointer() async throws -> CGImage {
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
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    /// Lines in reading order: top to bottom, then left to right within a row.
    private static func recognizeLines(in image: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let observations = (request.results ?? []).compactMap { observation -> (box: CGRect, text: String)? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : (observation.boundingBox, text)
        }
        return sortedInReadingOrder(observations)
    }

    /// Vision boxes are normalized with the origin at the bottom left.
    static func sortedInReadingOrder(_ items: [(box: CGRect, text: String)]) -> [String] {
        items.sorted { a, b in
            let rowTolerance = min(a.box.height, b.box.height) / 2
            if abs(a.box.midY - b.box.midY) > rowTolerance {
                return a.box.midY > b.box.midY
            }
            return a.box.minX < b.box.minX
        }
        .map(\.text)
    }

    /// Awaits a capture started at key-down, but no longer than the release
    /// budget past key-up.
    static func awaitSnapshot(
        _ task: Task<Snapshot?, Never>
    ) async -> (snapshot: Snapshot?, waitedMilliseconds: Int) {
        let startedAt = Date()
        let snapshot: Snapshot? = await withTaskGroup(of: Snapshot?.self) { group in
            group.addTask { await task.value }
            group.addTask {
                try? await Task.sleep(for: releaseWaitBudget)
                return nil
            }
            // Whichever finishes first; a timeout yields nil.
            let first = await group.next()
            group.cancelAll()
            return first.flatMap { $0 }
        }
        return (snapshot, milliseconds(startedAt, Date()))
    }

    private static func milliseconds(_ start: Date, _ end: Date) -> Int {
        Int((end.timeIntervalSince(start) * 1_000).rounded())
    }
}
