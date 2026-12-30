//
//  LocalTextRecognizer.swift
//  snap
//
//  On-device OCR that survives macOS deleting the model it uses.
//

import CoreGraphics
import Foundation
import SharedUI

/// Reads in this process, which is quickest, and falls back to
/// `TextRecognitionHelper` when that fails.
@MainActor
final class LocalTextRecognizer {
    typealias Recognize = @Sendable (CGImage, OCRRecognitionMode) async throws -> [String]

    /// Even a full display takes well under a second once the model is
    /// loaded, so a read still going after this is waiting for the model.
    nonisolated static let slowReadDelay = Duration.seconds(1.5)

    private let recognizeInProcess: Recognize
    private let recognizeInHelper: Recognize
    private let slowReadDelay: Duration
    /// The helper has worked since this process last lost its model, so the
    /// model is rebuilt and the next helper will be quick.
    private var helperIsReady = false

    init(
        slowReadDelay: Duration = LocalTextRecognizer.slowReadDelay,
        inProcess: @escaping Recognize,
        inHelper: @escaping Recognize
    ) {
        self.slowReadDelay = slowReadDelay
        recognizeInProcess = inProcess
        recognizeInHelper = inHelper
    }

    /// `onPreparingModel` is called at most once, when the text will take a
    /// while because macOS is rebuilding the model.
    func lines(
        in image: CGImage,
        mode: OCRRecognitionMode,
        onPreparingModel: @escaping @MainActor () -> Void
    ) async throws -> [String] {
        var hasSaidPreparing = false
        func sayPreparing() {
            guard !hasSaidPreparing else { return }
            hasSaidPreparing = true
            onPreparingModel()
        }
        let slowRead = Task { @MainActor in
            try await Task.sleep(for: slowReadDelay)
            try Task.checkCancellation()
            sayPreparing()
        }
        defer { slowRead.cancel() }

        return try await withTaskCancellationHandler {
            do {
                return try await recognizeInProcess(image, mode)
            } catch where TextRecognitionHelper.canHelp(after: error) {
                try Task.checkCancellation()
                SnapLog.warning(
                    .capture,
                    "OCR failed in this process, trying the helper: \(error.localizedDescription)"
                )
                if !helperIsReady { sayPreparing() }
                let clock = ContinuousClock()
                let start = clock.now
                do {
                    let lines = try await recognizeInHelper(image, mode)
                    helperIsReady = true
                    SnapLog.notice(.capture, "OCR helper read \(lines.count) line(s) in \(clock.now - start)")
                    return lines
                } catch {
                    if !(error is CancellationError) { helperIsReady = false }
                    throw error
                }
            }
        } onCancel: {
            slowRead.cancel()
        }
    }
}
