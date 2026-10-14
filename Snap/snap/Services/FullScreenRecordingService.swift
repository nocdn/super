//
//  FullScreenRecordingService.swift
//  snap
//
//  Full-display screen recording via ScreenCaptureKit (display points ×
//  backing scale = native pixels, configurable FPS, cursor on, no click
//  highlights). Stop control is a temporary NSStatusItem.
//

import AppKit
import Combine
import Foundation

@MainActor
final class FullScreenRecordingService: ObservableObject {
    static let shared = FullScreenRecordingService()

    private enum Phase: Equatable {
        case idle
        case starting(UUID)
        case recording(UUID)
        case finalizing(UUID)
    }

    private var recordedScreenFrame: CGRect?
    private var preferredScreen: NSScreen?
    @Published private var phase = Phase.idle {
        didSet { HotkeyManager.shared.recordingStateDidChange() }
    }

    private init() {}

    var isRecording: Bool {
        AppState.shared.isRecordingScreen
    }

    var isActive: Bool {
        phase != .idle
    }

    var isCapturing: Bool {
        if case .recording = phase { return true }
        return false
    }

    /// Records the display under the mouse (or main display) and presents the
    /// same corner preview used for selection recordings.
    func start() async {
        let state = AppState.shared
        guard !state.isRecordingScreen, phase == .idle else { return }

        if state.isRecordingSelection || RegionRecorder.shared.isActive {
            state.showToast("Already recording")
            return
        }

        let pickerLease = ColorPickerSession.shared.beginCaptureLease()
        defer { ColorPickerSession.shared.endCaptureLease(pickerLease) }
        let focusRestoration = ColorSamplerService.shared.isActive
            ? nil
            : ApplicationFocusRestoration.capture()
        defer { focusRestoration?.restore() }
        let operationID = UUID()
        phase = .starting(operationID)

        let permitted = await PermissionService.requestScreenRecordingOnLaunch()
        guard phase == .starting(operationID) else { return }
        guard permitted else {
            phase = .idle
            state.showToast("Grant Screen Recording in System Settings")
            return
        }

        let mouse = NSEvent.mouseLocation
        let screen = pickerLease.displayID.flatMap {
            ScreenGeometry.screen(displayID: $0)
        } ?? ScreenGeometry.screen(containing: mouse)
        guard let screen else {
            phase = .idle
            state.showToast("No display to record")
            return
        }

        do {
            try await RegionRecorder.shared.startFullDisplay(
                screen: screen,
                excludingWindowNumbers: CaptureExclusionRegistry.shared.windowNumbers,
                pickerLease: pickerLease,
                operationID: operationID
            )
            guard phase == .starting(operationID) else {
                await RegionRecorder.shared.discardRecording(operationID: operationID)
                return
            }
            phase = .recording(operationID)
            recordedScreenFrame = screen.frame
            preferredScreen = screen
            state.isRecordingScreen = true

            RecordingStopStatusItem.shared.show(for: .fullScreen)

            SnapLog.info(
                .capture,
                "full-screen record START display=\(screen.localizedName) \(SnapLog.r(screen.frame))"
            )
        } catch {
            guard phase == .starting(operationID) else { return }
            phase = .idle
            recordedScreenFrame = nil
            preferredScreen = nil
            state.isRecordingScreen = false
            RecordingStopStatusItem.shared.hide()
            state.showToast(RegionRecorder.startFailureMessage(for: error))
            SnapLog.error(
                .capture,
                "full-screen record start failed: \(error.localizedDescription)"
            )
        }
    }

    /// Stops capture, removes the status item, applies delivery settings, and shows preview.
    /// Explicit save/copy intents augment rather than replace automatic settings.
    func stop(
        destination: RecordingDeliveryIntent = .automatic,
        outputFormat: RecordingFormat? = nil
    ) async {
        let state = AppState.shared
        guard state.isRecordingScreen,
              case let .recording(operationID) = phase else { return }
        let focusRestoration = ColorSamplerService.shared.isActive
            ? nil
            : ApplicationFocusRestoration.capture()
        defer { focusRestoration?.restore() }
        phase = .finalizing(operationID)
        defer {
            if phase == .finalizing(operationID) { phase = .idle }
        }

        // Drop the red stop item immediately so it is not held on-screen.
        RecordingStopStatusItem.shared.hide()
        state.isRecordingScreen = false

        let sourceFrame = recordedScreenFrame
        let screen = preferredScreen
        recordedScreenFrame = nil
        preferredScreen = nil

        let previewPlacement = AppSettings.shared.recordingPreviewPlacement
        let convertsToGIF = (outputFormat ?? RegionRecorder.shared.currentRecordingFormat) == .gif
        let pendingPreview = RegionRecorder.shared.endTakingFrames()
        var conversionToken: RecordingPreviewToken?
        // Off to the corner at once, from the first frame; the file is
        // finished (and delivered) behind it.
        if previewPlacement != .disabled, let sourceFrame, let pendingPreview {
            conversionToken = ScreenshotPreviewController.shared.presentPendingRecording(
                pendingPreview.image,
                duration: pendingPreview.duration,
                from: sourceFrame,
                on: screen,
                placement: previewPlacement,
                convertsToGIF: convertsToGIF
            )
        }
        do {
            let outcome = try await RecordingDeliveryService.finish(
                operationID: operationID,
                destination: destination,
                generatePreview: previewPlacement != .disabled,
                outputFormat: outputFormat
            ) { preview, lease in
                if let conversionToken {
                    ScreenshotPreviewController.shared.attachRecordingPlayback(conversionToken, lease: lease)
                    return
                }
                guard let sourceFrame else {
                    lease.markPreviewDismissed()
                    return
                }
                conversionToken = ScreenshotPreviewController.shared.presentPendingRecording(
                    preview.image,
                    duration: preview.duration,
                    from: sourceFrame,
                    on: screen,
                    placement: previewPlacement,
                    convertsToGIF: true
                )
                if let conversionToken {
                    ScreenshotPreviewController.shared.attachRecordingPlayback(conversionToken, lease: lease)
                } else {
                    lease.markPreviewDismissed()
                }
            }
            if outcome.didAttemptSave, !outcome.didSave,
               outcome.didAttemptCopy, !outcome.didCopyToClipboard {
                state.showToast("Couldn't save or copy recording")
            } else if outcome.didAttemptSave, !outcome.didSave {
                state.showToast("Couldn't save recording")
            } else if outcome.didAttemptCopy, !outcome.didCopyToClipboard {
                state.showToast("Couldn't copy recording")
                SnapLog.error(.capture, "clipboard write failed for \(outcome.url.lastPathComponent)")
            }
            if let error = outcome.conversionError {
                state.showToast("Couldn't convert to GIF; kept MP4")
                SnapLog.error(.capture, error.localizedDescription)
            }

            if let conversionToken {
                if outcome.didCopyToClipboard {
                    ScreenshotPreviewController.shared.markPreviewAsPasteDismissable(conversionToken)
                }
                _ = ScreenshotPreviewController.shared.completeRecordingPreview(
                    conversionToken,
                    finalURL: outcome.url,
                    showsSaveButton: !outcome.didSave
                )
            } else if let sourceFrame, let preview = outcome.preview {
                ScreenshotPreviewController.shared.presentVideo(
                    preview.image,
                    videoURL: outcome.url,
                    duration: preview.duration,
                    from: sourceFrame,
                    on: screen,
                    placement: previewPlacement,
                    showsSaveButton: !outcome.didSave,
                    dismissOnPaste: outcome.didCopyToClipboard
                )
            } else if let error = outcome.previewError {
                if !outcome.hadDeliveryFailure {
                    state.showToast(outcome.fallbackMessage)
                }
                SnapLog.warning(.capture, "full-screen preview failed: \(error.localizedDescription)")
            }

            SnapLog.info(
                .capture,
                "full-screen record \(outcome.logAction) \(outcome.url.lastPathComponent)"
            )
        } catch {
            if let conversionToken {
                if let deliveryError = error as? RecordingDeliveryService.DeliveryError {
                    _ = ScreenshotPreviewController.shared.completeRecordingPreview(
                        conversionToken,
                        finalURL: deliveryError.recoverableURL,
                        showsSaveButton: deliveryError.showsSaveButton
                    )
                    state.showToast(deliveryError.localizedDescription)
                    SnapLog.error(.capture, "recording delivery failed: \(error.localizedDescription)")
                    return
                }
                // It flew before the file was finished; it goes with it.
                ScreenshotPreviewController.shared.failRecordingPreview(conversionToken)
            }
            let settings = AppSettings.shared
            if destination == .automatic,
               !settings.recordingAutomaticallySaves,
               settings.recordingAutomaticallyCopies {
                state.showToast("Couldn't copy recording")
            } else if destination == .automatic,
                      !settings.recordingAutomaticallySaves,
                      !settings.recordingAutomaticallyCopies {
                state.showToast("Couldn't finish recording")
            } else if destination == .copy {
                state.showToast("Couldn't copy recording")
            } else {
                state.showToast("Couldn't save recording")
            }
            SnapLog.error(
                .capture,
                "full-screen record stop failed: \(error.localizedDescription)"
            )
        }
    }

    func stopIfNeeded() async {
        if case let .starting(operationID) = phase {
            phase = .idle
            RegionRecorder.shared.cancelStart(operationID: operationID)
            await RegionRecorder.shared.discardRecording(operationID: operationID)
            return
        }
        guard AppState.shared.isRecordingScreen else { return }
        await stop()
    }

    @discardableResult
    func recordingCaptureDidFail(operationID: UUID) -> Bool {
        guard phase == .starting(operationID)
                || phase == .recording(operationID) else { return false }
        phase = .idle
        recordedScreenFrame = nil
        preferredScreen = nil
        AppState.shared.isRecordingScreen = false
        RecordingStopStatusItem.shared.hide()
        AppState.shared.showToast("Recording stopped unexpectedly")
        return true
    }

}
