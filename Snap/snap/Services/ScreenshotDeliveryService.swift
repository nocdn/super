//
//  ScreenshotDeliveryService.swift
//  snap
//
//  Shared clipboard and animated-preview delivery for captured images.
//

import AppKit
import CoreGraphics
import Foundation

@MainActor
enum ScreenshotDeliveryService {
    static func deliver(
        _ image: CGImage,
        from sourceFrame: CGRect,
        on preferredScreen: NSScreen? = nil,
        capturedContent: CapturedContentInfo? = nil,
        forceCopyToClipboard: Bool = false,
        allowsAutomaticSave: Bool = true,
        feedbackTrace: ScreenshotFeedbackTrace? = nil
    ) async throws {
        try Task.checkCancellation()
        let settings = AppSettings.shared
        let shouldCopy = forceCopyToClipboard || settings.pictureAutomaticallyCopies
        var didSave = false
        var savedFileURL: URL?
        var didCopy = false
        var deliveryError: DeliveryError?
        if shouldCopy {
            didCopy = ClipboardService.copyJPEG(image)
            if !didCopy {
                deliveryError = .clipboardWriteFailed
            }
        }

        let content = capturedContent ?? CapturedApplicationResolver.info(for: sourceFrame)
        let fileNameStem = MediaFilenameTemplate.resolvedStem(
            template: settings.pictureFilenameTemplate,
            fallback: MediaFilenameTemplate.captureDefault,
            appName: content.appName,
            windowTitle: content.windowTitle,
            width: image.width,
            height: image.height,
            lowercaseAppName: settings.pictureLowercaseAppName
        )
        if allowsAutomaticSave, settings.pictureAutomaticallySaves {
            do {
                let folder = URL(
                    fileURLWithPath: settings.pictureSaveFolderPath,
                    isDirectory: true
                )
                let destination = try await Task.detached(priority: .userInitiated) {
                    try MediaFileStore.writePNG(
                        image,
                        to: folder,
                        fileNameStem: fileNameStem
                    )
                }.value
                try Task.checkCancellation()
                didSave = true
                savedFileURL = destination
                SnapLog.info(.capture, "automatically saved \(destination.lastPathComponent)")
            } catch {
                deliveryError = deliveryError ?? .saveFailed(error)
            }
        }

        let previewPlacement = settings.picturePreviewPlacement
        try Task.checkCancellation()
        if previewPlacement != .disabled {
            ScreenshotPreviewController.shared.present(
                image,
                fileNameStem: fileNameStem,
                from: sourceFrame,
                on: preferredScreen,
                placement: previewPlacement,
                showsSaveButton: !didSave,
                savedFileURL: savedFileURL,
                feedbackTrace: feedbackTrace,
                dismissOnPaste: didCopy
            )
        }

        if let deliveryError {
            throw deliveryError
        }
    }

    private enum DeliveryError: LocalizedError {
        case clipboardWriteFailed
        case saveFailed(Error)

        var errorDescription: String? {
            switch self {
            case .clipboardWriteFailed:
                return "Could not write the screenshot to the clipboard"
            case .saveFailed(let error):
                return "Could not save the screenshot: \(error.localizedDescription)"
            }
        }
    }
}
