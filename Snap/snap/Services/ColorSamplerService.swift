//
//  ColorSamplerService.swift
//  snap
//

import AppKit
import CoreGraphics

@MainActor
final class ColorSamplerService {
    static let shared = ColorSamplerService()

    private var sampleTask: Task<Void, Never>?

    var isActive: Bool { sampleTask != nil }

    private init() {}

    func pickColor() {
        let requestStartedAt = ProcessInfo.processInfo.systemUptime
        let pickerUnavailable = isPickerUnavailable
        guard !isActive, !pickerUnavailable else {
            SnapLog.warning(
                .capture,
                "color picker startup rejected active=\(isActive) unavailable=\(pickerUnavailable)"
            )
            NSSound.beep()
            return
        }
        SnapLog.info(.capture, "color picker startup requested")
        // As it is now, a one-time choice from the capture toolbar included.
        let copyFormat = AppSettings.shared.captureOptions.colorCopyFormat

        sampleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.sampleTask = nil }
            let permissionStartedAt = ProcessInfo.processInfo.systemUptime
            var hasScreenAccess = CGPreflightScreenCaptureAccess()
            let permissionSource = hasScreenAccess ? "preflight" : "request"
            if !hasScreenAccess {
                hasScreenAccess = await PermissionService.requestScreenRecordingOnLaunch()
            }
            let permissionFinishedAt = ProcessInfo.processInfo.systemUptime
            SnapLog.info(
                .capture,
                "color picker startup stage=permission source=\(permissionSource) "
                    + "step=\(SnapLog.ms(permissionFinishedAt - permissionStartedAt)) "
                    + "total=\(SnapLog.ms(permissionFinishedAt - requestStartedAt))"
            )
            guard hasScreenAccess else {
                SnapLog.warning(.capture, "color picker blocked without Screen Recording permission")
                return
            }
            guard !self.isPickerUnavailable else { return }
            let preparationStartedAt = ProcessInfo.processInfo.systemUptime
            CursorStatusPillPresenter.shared.dismiss()
            let focusRestoration = ApplicationFocusRestoration.capture()
            defer { focusRestoration.restore() }
            let recordingIsActive = RegionRecorder.shared.isRecording
            if !recordingIsActive {
                MeasurementSession.shared.prepareForSystemSelector()
            }
            let preparationFinishedAt = ProcessInfo.processInfo.systemUptime
            SnapLog.info(
                .capture,
                "color picker startup stage=selector-ready recording=\(recordingIsActive) "
                    + "step=\(SnapLog.ms(preparationFinishedAt - preparationStartedAt)) "
                    + "total=\(SnapLog.ms(preparationFinishedAt - requestStartedAt))"
            )
            let color = await HotkeyManager.shared
                .withNativeSystemSelectorActive {
                    if recordingIsActive {
                        await ColorPickerSession.shared.selectColor(
                            requestStartedAt: requestStartedAt
                        )
                    } else {
                        await MeasurementSession.shared
                            .withMeasurementOverlaysInvisible {
                                await ColorPickerSession.shared.selectColor(
                                    requestStartedAt: requestStartedAt
                                )
                            }
                    }
                }
            guard !Task.isCancelled, let color else { return }

            let copyValue = color.copyString(for: copyFormat)
            guard ClipboardService.copy(copyValue) else {
                SnapLog.error(.capture, "could not copy sampled color")
                return
            }
            // Feedback remains canonical HEX regardless of the clipboard format.
            CursorStatusPillPresenter.shared.show(text: color.hexString)
            SnapLog.info(.capture, "sampled color copied as \(copyFormat.displayName)")
        }
    }

    func cancel() {
        sampleTask?.cancel()
        ColorPickerSession.shared.cancel()
    }

    private var isPickerUnavailable: Bool {
        AreaScreenshotController.shared.hasActiveSelector
            || ScrollingPageCaptureService.isActive
            || (!RegionRecorder.shared.isRecording
                && (FullScreenRecordingService.shared.isActive
                    || MeasurementSession.shared.isSelectionRecordingActive
                    || RegionRecorder.shared.isActive))
    }
}
