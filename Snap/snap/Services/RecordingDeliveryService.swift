//
//  RecordingDeliveryService.swift
//  snap
//

import Foundation

/// How a keyboard/menu action augments the user's automatic recording delivery
/// settings. Save and copy are additive: ⌘S always saves but still auto-copies
/// when enabled, while ⌘C always copies but still auto-saves when enabled.
enum RecordingDeliveryIntent: Equatable {
    case automatic
    case save
    case copy
}

@MainActor
final class RecordingPreviewFileLease {
    let url: URL
    private var conversionFinished = false
    private var previewDismissed = false

    init(url: URL) {
        self.url = url
    }

    func markConversionFinished(preservingFileIfDismissed: Bool = false) {
        if preservingFileIfDismissed, previewDismissed { return }
        conversionFinished = true
        removeIfUnused()
    }

    func markPreviewDismissed() {
        previewDismissed = true
        removeIfUnused()
    }

    private func removeIfUnused() {
        guard conversionFinished, previewDismissed else { return }
        MediaFileStore.removeFile(at: url)
    }
}

@MainActor
enum RecordingDeliveryService {
    struct Outcome {
        let url: URL
        let preview: RecordedVideoPreview?
        let previewError: Error?
        let fallbackMessage: String
        let logAction: String
        let didAttemptSave: Bool
        let didSave: Bool
        let didAttemptCopy: Bool
        let didCopyToClipboard: Bool
        let conversionError: Error?

        var hadDeliveryFailure: Bool {
            (didAttemptSave && !didSave) || (didAttemptCopy && !didCopyToClipboard)
        }
    }

    static func finish(
        operationID: UUID,
        destination: RecordingDeliveryIntent,
        generatePreview: Bool = true,
        outputFormat: RecordingFormat? = nil,
        onGIFConversionStarted: ((RecordedVideoPreview, RecordingPreviewFileLease) -> Void)? = nil
    ) async throws -> Outcome {
        var conversionPreview: RecordedVideoPreview?
        var previewFileLease: RecordingPreviewFileLease?
        var conversionError: Error?
        var didCompleteDelivery = false
        let temporaryURL: URL
        do {
            temporaryURL = try await RegionRecorder.shared.stop(
                operationID: operationID,
                outputFormat: outputFormat
            ) { mp4URL in
                guard generatePreview, let onGIFConversionStarted else { return false }
                do {
                    let preview = try await RecordedVideoPreviewService.load(from: mp4URL)
                    let lease = RecordingPreviewFileLease(url: mp4URL)
                    conversionPreview = preview
                    previewFileLease = lease
                    onGIFConversionStarted(preview, lease)
                    return true
                } catch {
                    SnapLog.warning(
                        .capture,
                        "loading GIF conversion preview failed: \(error.localizedDescription)"
                    )
                    return false
                }
            }
        } catch let error as RegionRecorder.RecorderError where error.recoveredMP4URL != nil {
            temporaryURL = error.recoveredMP4URL!
            conversionError = error
        } catch {
            previewFileLease?.markConversionFinished()
            throw error
        }
        defer {
            previewFileLease?.markConversionFinished(
                preservingFileIfDismissed: conversionError != nil && !didCompleteDelivery
            )
        }
        let preservesTemporaryPlaybackFile = conversionError != nil && conversionPreview != nil
        let url: URL
        let fallbackMessage: String
        let logAction: String
        let didAttemptSave: Bool
        let didSave: Bool
        let didAttemptCopy: Bool
        let didCopy: Bool

        do {
            let settings = AppSettings.shared
            let shouldSave = settings.recordingAutomaticallySaves || destination == .save
            let shouldCopy = settings.recordingAutomaticallyCopies || destination == .copy
            let saveFolder = URL(
                fileURLWithPath: settings.recordingSaveFolderPath,
                isDirectory: true
            )
            didAttemptSave = shouldSave
            didAttemptCopy = shouldCopy

            if shouldSave {
                do {
                    url = try await Task.detached(priority: .userInitiated) {
                        if preservesTemporaryPlaybackFile {
                            try MediaFileStore.copyRecording(temporaryURL, to: saveFolder)
                        } else {
                            try MediaFileStore.moveRecording(temporaryURL, to: saveFolder)
                        }
                    }.value
                    didSave = true
                } catch {
                    SnapLog.error(
                        .capture,
                        "automatic recording save failed: \(error.localizedDescription)"
                    )
                    url = try await Task.detached(priority: .userInitiated) {
                        if preservesTemporaryPlaybackFile {
                            try MediaFileStore.copyRecordingForClipboard(temporaryURL)
                        } else {
                            try MediaFileStore.promoteRecordingForClipboard(temporaryURL)
                        }
                    }.value
                    didSave = false
                }
            } else {
                url = try await Task.detached(priority: .userInitiated) {
                    if preservesTemporaryPlaybackFile {
                        try MediaFileStore.copyRecordingForClipboard(temporaryURL)
                    } else {
                        try MediaFileStore.promoteRecordingForClipboard(temporaryURL)
                    }
                }.value
                didSave = false
            }

            didCopy = shouldCopy && ClipboardService.copyFileURL(url)
            if destination == .copy, shouldCopy, !didCopy, !didSave {
                didCompleteDelivery = true
                do {
                    let fallbackURL = try await Task.detached(priority: .userInitiated) {
                        try MediaFileStore.moveRecordingToDownloads(url)
                    }.value
                    throw DeliveryError.clipboardWriteFailed(
                        fallbackURL,
                        savedToDownloads: true
                    )
                } catch let error as DeliveryError {
                    throw error
                } catch {
                    throw DeliveryError.clipboardWriteFailed(
                        url,
                        savedToDownloads: false
                    )
                }
            }
            switch (didSave, didCopy) {
            case (true, true):
                fallbackMessage = "Copied"
                logAction = "copied and saved"
            case (true, false):
                fallbackMessage = "Saved"
                logAction = shouldCopy ? "saved (clipboard failed)" : "saved"
            case (false, true):
                fallbackMessage = "Copied"
                logAction = shouldSave ? "copied (save failed)" : "copied"
            case (false, false):
                fallbackMessage = "Finished"
                if shouldSave, shouldCopy {
                    logAction = "finished (save and clipboard failed)"
                } else if shouldSave {
                    logAction = "finished (save failed)"
                } else if shouldCopy {
                    logAction = "finished (clipboard failed)"
                } else {
                    logAction = "finished"
                }
            }
        } catch let error as DeliveryError {
            throw error
        } catch {
            SnapLog.error(.capture, "recording delivery failed: \(error.localizedDescription)")
            throw DeliveryError.fileDeliveryFailed(temporaryURL)
        }
        didCompleteDelivery = true

        if !generatePreview, !didAttemptSave, !didAttemptCopy {
            MediaFileStore.removeFile(at: url)
        }

        guard generatePreview else {
            return Outcome(
                url: url,
                preview: nil,
                previewError: nil,
                fallbackMessage: fallbackMessage,
                logAction: logAction,
                didAttemptSave: didAttemptSave,
                didSave: didSave,
                didAttemptCopy: didAttemptCopy,
                didCopyToClipboard: didCopy,
                conversionError: conversionError
            )
        }

        if let conversionPreview {
            return Outcome(
                url: url,
                preview: conversionPreview,
                previewError: nil,
                fallbackMessage: fallbackMessage,
                logAction: logAction,
                didAttemptSave: didAttemptSave,
                didSave: didSave,
                didAttemptCopy: didAttemptCopy,
                didCopyToClipboard: didCopy,
                conversionError: conversionError
            )
        }

        do {
            let preview = try await RecordedVideoPreviewService.load(from: url)
            return Outcome(
                url: url,
                preview: preview,
                previewError: nil,
                fallbackMessage: fallbackMessage,
                logAction: logAction,
                didAttemptSave: didAttemptSave,
                didSave: didSave,
                didAttemptCopy: didAttemptCopy,
                didCopyToClipboard: didCopy,
                conversionError: conversionError
            )
        } catch {
            return Outcome(
                url: url,
                preview: nil,
                previewError: error,
                fallbackMessage: fallbackMessage,
                logAction: logAction,
                didAttemptSave: didAttemptSave,
                didSave: didSave,
                didAttemptCopy: didAttemptCopy,
                didCopyToClipboard: didCopy,
                conversionError: conversionError
            )
        }
    }

    enum DeliveryError: LocalizedError {
        case clipboardWriteFailed(URL, savedToDownloads: Bool)
        case fileDeliveryFailed(URL)

        var recoverableURL: URL {
            switch self {
            case let .clipboardWriteFailed(url, _), let .fileDeliveryFailed(url):
                url
            }
        }

        var showsSaveButton: Bool {
            switch self {
            case let .clipboardWriteFailed(_, savedToDownloads):
                !savedToDownloads
            case .fileDeliveryFailed:
                true
            }
        }

        var errorDescription: String? {
            switch self {
            case let .clipboardWriteFailed(_, savedToDownloads):
                savedToDownloads
                    ? "Could not copy the recording; saved to Downloads"
                    : "Could not copy the recording"
            case .fileDeliveryFailed:
                "Could not save the recording"
            }
        }
    }
}
