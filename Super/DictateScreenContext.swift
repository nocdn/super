import AppKit
import CoreGraphics
import CoreText
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import SharedUI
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

    /// Captures the display under the mouse pointer and reads every line of
    /// text on it with Vision's accurate recognizer.
    static func capture() async throws -> Snapshot {
        guard hasPermission else { throw CaptureError.permissionDenied }
        let startedAt = Date()
        let image = try await captureDisplayUnderPointer()
        let capturedAt = Date()
        let lines = try await readLines(in: image)
        let ocrFinishedAt = Date()

        return Snapshot(
            recognizedLines: lines,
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

    /// Reads in this process, which is quickest, or in `TextRecognitionHelper`
    /// when that fails: macOS deletes the OCR model when the disk runs low,
    /// and Super could then read nothing until it was relaunched. The helper
    /// may first take half a minute to rebuild the model. The dictation goes
    /// ahead without its screen text, and the next one has it again.
    static func readLines(
        in image: CGImage,
        inProcess: @Sendable (CGImage) throws -> [String] = { try recognizeLines(in: $0) },
        inHelper: @Sendable (CGImage) async throws -> [String] = {
            try await TextRecognitionHelper.shared.lines(in: $0)
        }
    ) async throws -> [String] {
        do {
            return try inProcess(image)
        } catch where TextRecognitionHelper.canHelp(after: error) {
            try Task.checkCancellation()
            DictateLog.warning(
                "Dictate screen text failed in this process, trying the helper; error=\(error.localizedDescription)"
            )
            return try await inHelper(image)
        }
    }

    /// Lines in reading order: top to bottom, then left to right within a row.
    static func recognizeLines(in image: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let observations = (request.results ?? []).compactMap { observation -> (box: CGRect, text: String)? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return (observation.boundingBox, candidate.string)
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

    private static let warmUpStarted = OSAllocatedUnfairLock(initialState: false)

    /// The recognizer's first run after launch loads its models and has taken
    /// close to a minute, so run it once on a small drawn sample in the
    /// background instead of during the first dictation.
    static func warmUpRecognition() {
        let alreadyStarted = warmUpStarted.withLock { started in
            defer { started = true }
            return started
        }
        guard !alreadyStarted else { return }
        Task.detached(priority: .utility) {
            let startedAt = Date()
            guard let image = recognitionSample() else { return }
            let lines = (try? recognizeLines(in: image)) ?? []
            DictateLog.info(
                "Dictate screen text recognizer warmed; milliseconds=\(milliseconds(startedAt, Date())); lines=\(lines.count)"
            )
        }
    }

    /// A line of black text on white, drawn without AppKit so it is safe
    /// off the main thread.
    private static func recognitionSample() -> CGImage? {
        let width = 480
        let height = 96
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateUIFontForLanguage(.system, 36, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font as Any,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Super Dictate 2026", attributes: attributes))
        context.textPosition = CGPoint(x: 24, y: 32)
        CTLineDraw(line, context)
        return context.makeImage()
    }

    private static func milliseconds(_ start: Date, _ end: Date) -> Int {
        Int((end.timeIntervalSince(start) * 1_000).rounded())
    }
}
