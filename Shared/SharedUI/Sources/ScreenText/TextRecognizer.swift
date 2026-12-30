import CoreGraphics
import Foundation

/// Reads the text in screenshots, on this Mac. Snap and Super share it.
///
/// `ScreenTextReader` reads it on the GPU. Vision steps in for scripts that
/// can't read, or if it fails, first in this process, which is quickest, then
/// in `TextRecognitionHelper`: macOS deletes Vision's models when the disk
/// runs low, and only a new process can rebuild them.
public actor TextRecognizer {
    public enum Mode: String, Sendable {
        case accurate
        /// Vision's quicker and much less exact model.
        case fast
    }

    /// Everything that does the reading, so that tests can stand in for it.
    struct Readers: Sendable {
        var prepare: @Sendable () -> Void
        var gpu: @Sendable (CGImage, _ pixelsPerPoint: CGFloat) async throws -> ScreenTextPage
        var vision: @Sendable (CGImage, Mode) async throws -> [ScreenTextLine]
        var helper: @Sendable (CGImage, Mode) async throws -> [ScreenTextLine]

        static let real = Readers(
            prepare: { ScreenTextReader.shared.prepare() },
            gpu: { try await ScreenTextReader.shared.page(in: $0, pixelsPerPoint: $1) },
            vision: { image, mode in
                try await Task.detached(priority: .userInitiated) {
                    try AppleTextReader.lines(in: image, isFast: mode == .fast)
                }.value
            },
            helper: { try await TextRecognitionHelper.shared.lines(in: $0, mode: $1) }
        )
    }

    private let readers: Readers
    private let log: @Sendable (String) -> Void
    private let slowReadDelay: Duration
    /// The helper has worked since this process last lost Vision's model, so
    /// the model is rebuilt and the next helper will be quick.
    private var helperIsReady = false

    /// `log` is told of anything unusual, never of the text itself.
    public init(log: @escaping @Sendable (String) -> Void) {
        self.init(readers: .real, log: log)
    }

    /// Even a full display takes well under a second or two, so a read still
    /// going after `slowReadDelay` is waiting for a model.
    init(readers: Readers, slowReadDelay: Duration = .seconds(1.5), log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.readers = readers
        self.slowReadDelay = slowReadDelay
        self.log = log
    }

    /// Loads the model, if it isn't, so that the next picture needn't wait.
    public nonisolated func prepare() { readers.prepare() }

    /// The lines of text in `image` in reading order. `pixelsPerPoint` is the
    /// scale of the display it shows. `onPreparingModel` is called at most
    /// once, when the text will take a while because a model isn't ready.
    public func lines(
        in image: CGImage,
        pixelsPerPoint: CGFloat = 2,
        mode: Mode = .accurate,
        onPreparingModel: @escaping @MainActor () -> Void = {}
    ) async throws -> [String] {
        let notice = Notice(onPreparingModel)
        let slowRead = Task { [slowReadDelay] in
            try await Task.sleep(for: slowReadDelay)
            await notice.give()
        }
        defer { slowRead.cancel() }
        return try await withTaskCancellationHandler {
            try await read(image, pixelsPerPoint, mode, notice).map(\.text)
        } onCancel: {
            slowRead.cancel()
        }
    }

    private func read(_ image: CGImage, _ pixelsPerPoint: CGFloat, _ mode: Mode, _ notice: Notice) async throws -> [ScreenTextLine] {
        guard mode == .accurate else { return try await readWithVision(image, mode, notice) }
        let page: ScreenTextPage
        do {
            page = try await readers.gpu(image, pixelsPerPoint)
        } catch {
            try Task.checkCancellation()
            log("OCR failed on the GPU, trying Vision: \(error.localizedDescription)")
            return try await readWithVision(image, mode, notice)
        }
        let doubt = page.doubt
        guard doubt > 0 else { return page.lines }

        // Perhaps in a script it doesn't know. If that's most of the text,
        // Vision is worth waiting for. If it's a word or an icon, only briefly.
        let isMostlyUnread = doubt > 0.3
        do {
            if isMostlyUnread { return page.lines(correctedBy: try await readWithVision(image, mode, notice)) }
            let area = page.doubtfulArea.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let part = image.cropping(to: area) else { return page.lines }
            let apple = try await Self.within(.seconds(1)) { try await self.readWithVision(part, mode, nil) }
            return page.lines(correctedBy: apple.map { line in
                var line = line
                line.bounds = line.bounds.offsetBy(dx: area.minX, dy: area.minY)
                return line
            })
        } catch {
            try Task.checkCancellation()
            log("OCR was unsure of \(Int(doubt * 100))% of the text, and Vision failed: \(error.localizedDescription)")
            if isMostlyUnread, page.lines.isEmpty { throw error }
            return page.lines
        }
    }

    private func readWithVision(_ image: CGImage, _ mode: Mode, _ notice: Notice?) async throws -> [ScreenTextLine] {
        do {
            return try await readers.vision(image, mode)
        } catch where TextRecognitionHelper.canHelp(after: error) {
            try Task.checkCancellation()
            log("Vision failed in this process, trying the helper: \(error.localizedDescription)")
            if !helperIsReady { await notice?.give() }
            let start = ContinuousClock.now
            do {
                let lines = try await readers.helper(image, mode)
                helperIsReady = true
                log("The OCR helper read \(lines.count) line(s) in \(ContinuousClock.now - start)")
                return lines
            } catch {
                if !(error is CancellationError) { helperIsReady = false }
                throw error
            }
        }
    }

    /// Tells the user, once, that a model is being prepared.
    @MainActor
    private final class Notice {
        private var action: (@MainActor () -> Void)?

        nonisolated init(_ action: @escaping @MainActor () -> Void) { self.action = action }

        func give() {
            guard !Task.isCancelled else { return }
            action?()
            action = nil
        }
    }

    struct TimedOut: LocalizedError {
        var errorDescription: String? { "It took too long." }
    }

    /// The result of `work`, or `TimedOut` if it takes longer than `limit`.
    /// Then the work carries on, but nobody waits for it: it's rebuilding the
    /// model that the next picture needs.
    private static func within<Value: Sendable>(_ limit: Duration, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let (results, continuation) = AsyncThrowingStream<Value, any Error>.makeStream()
        let timer = Task {
            try await Task.sleep(for: limit)
            continuation.finish(throwing: TimedOut())
        }
        defer { timer.cancel() }
        Task {
            do {
                continuation.yield(try await work())
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        for try await result in results { return result }
        throw CancellationError()
    }
}
