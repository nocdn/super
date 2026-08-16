//
//  SelectionRecordingService.swift
//  snap
//
//  Purple drag-to-record entry point. Once an exact area is chosen, control
//  passes to MeasurementSession so every recording path shares one lifecycle.
//

import AppKit
import Foundation

@MainActor
enum SelectionRecordingService {
    private static var isSelecting = false

    static func selectAndStart() async {
        guard !isSelecting else { return }

        let state = AppState.shared
        guard !state.isRecordingScreen,
              !FullScreenRecordingService.shared.isActive,
              !MeasurementSession.shared.isSelectionRecordingActive,
              !RegionRecorder.shared.isActive else {
            state.showToast("Already recording")
            NSSound.beep()
            return
        }

        isSelecting = true
        let focusRestoration = ApplicationFocusRestoration.capture()
        defer {
            isSelecting = false
            focusRestoration.restore()
        }

        // The area selector replaces any measurement or restored-selection UI.
        // This also guarantees that its exact rectangle, rather than a prior
        // measurement, becomes the shared recording selection.
        if state.hasActiveMeasurementUI {
            state.stopMeasuring()
        }
        ScreenshotPreviewController.shared.dismissIfPresented()

        guard await PermissionService.requestScreenRecordingOnLaunch() else {
            state.showToast("Grant Screen Recording in System Settings")
            SnapLog.warning(.capture, "selection recording blocked — no Screen Recording permission")
            return
        }

        guard let selection = await AreaScreenshotController.shared.selectRecordingRegion() else {
            SnapLog.info(.capture, "recording selection cancelled")
            return
        }
        var installedRecordingOverlay = false
        defer {
            AreaScreenshotController.shared.finishRecordingSelection(selection)
            if installedRecordingOverlay {
                state.selectionOpacity = 1
                MeasurementSession.shared.renderOverlayImmediately()
            }
            selection.restoreApplicationFocus()
        }

        // A different start should not normally be possible while the selector
        // owns input, but re-check before installing the shared measurement UI.
        guard !state.isRecordingScreen,
              !FullScreenRecordingService.shared.isActive,
              !MeasurementSession.shared.isSelectionRecordingActive,
              !RegionRecorder.shared.isActive else {
            state.showToast("Already recording")
            return
        }

        state.presentSelection(selection.rect, visualStyle: .recording)
        // Keep the committed overlay transparent while the identical selector
        // remains visible. Otherwise their translucent fills stack and briefly
        // look like a brighter purple flash on mouse-up.
        state.selectionOpacity = 0
        installedRecordingOverlay = true
        MeasurementSession.shared.renderOverlayImmediately()
        await MeasurementSession.shared.startSelectionRecording()
    }
}
