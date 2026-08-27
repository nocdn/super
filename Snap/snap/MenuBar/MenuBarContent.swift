//
//  MenuBarContent.swift
//  snap
//
//  Status-item menu — the only non-measurement UI.
//

import AppKit
import SharedUI
import Carbon.HIToolbox
import SwiftUI

struct MenuBarContent: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var measurementSession = MeasurementSession.shared
    @ObservedObject private var fullScreenRecorder = FullScreenRecordingService.shared
    @ObservedObject private var regionRecorder = RegionRecorder.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(state.isMeasuring ? "Stop Measuring" : "Start Measuring") {
                state.toggleMeasuring()
            }
            .keyboardShortcut(settings.measureShortcut?.swiftUIShortcut)

            Button("Restore Last Measurement") {
                state.restoreLastMeasurement()
            }
            .keyboardShortcut(settings.restoreLastMeasurementShortcut?.swiftUIShortcut)
            .disabled(state.lastMeasurementSelection == nil)

            Divider()

            Button("Screenshot Screen") {
                Task { await SystemScreenshotService.captureScreenToClipboard() }
            }
            .keyboardShortcut(settings.screenshotScreenShortcut?.swiftUIShortcut)

            Button("Screenshot Selection") {
                Task { await SystemScreenshotService.captureSelectionToClipboard() }
            }
            .keyboardShortcut(settings.screenshotSelectionShortcut?.swiftUIShortcut)

            Button("Screenshot Window") {
                Task { await SystemScreenshotService.captureActiveWindowToClipboard() }
            }
            .keyboardShortcut(settings.screenshotWindowShortcut?.swiftUIShortcut)

            Button("Recognize Text Selection") {
                Task { await SystemScreenshotService.recognizeSelectionToClipboard() }
            }
            .keyboardShortcut(settings.recognizeTextShortcut?.swiftUIShortcut)

            Button("Pick Color") {
                ColorSamplerService.shared.pickColor()
            }
            .keyboardShortcut(settings.pickColorShortcut?.swiftUIShortcut)

            Button("Screenshot Page") {
                Task { await SystemScreenshotService.captureBrowserPageToClipboard() }
            }
            .keyboardShortcut(settings.screenshotPageShortcut?.swiftUIShortcut)

            Button("Screenshot Full Page") {
                Task { await SystemScreenshotService.captureBrowserFullPageToClipboard() }
            }
            .keyboardShortcut(settings.screenshotFullPageShortcut?.swiftUIShortcut)

            Divider()

            Button("Screen Record Selection") {
                Task { await SelectionRecordingService.selectAndStart() }
            }
            .keyboardShortcut(settings.selectionRecordingShortcut?.swiftUIShortcut)
            .disabled(recordingControlsDisabled)

            Button("Screen Record Screen") {
                Task { await fullScreenRecorder.start() }
            }
            .keyboardShortcut(settings.fullScreenRecordingShortcut?.swiftUIShortcut)
            .disabled(recordingControlsDisabled)

            Toggle("Record audio", isOn: $settings.recordingAudioEnabled)
                .disabled(recordingControlsDisabled)

            Picker("Audio Source", selection: $settings.recordingAudioSource) {
                ForEach(RecordingAudioSource.allCases) { source in
                    Text(source.displayName).tag(source)
                }
            }
            .pickerStyle(.menu)
            .disabled(
                !settings.recordingAudioEnabled
                    || recordingControlsDisabled
            )

            Divider()

            Button("Clear Guides") {
                state.clearGuides()
            }
            .disabled(state.guides.isEmpty)

            Button("Clear Held Measurements") {
                state.clearHeldMeasurements()
            }
            .disabled(state.heldMeasurements.isEmpty)

            Divider()

            if !state.hasScreenPermission {
                Button("Request Screen Recording…") {
                    Task {
                        let ok = await PermissionService.requestScreenRecordingOnLaunch()
                        if ok {
                            // Same sequencing as launch: IM then Accessibility after capture works.
                            await PermissionService.requestRemainingPermissionsAfterScreenRecordingReady(
                                settleFirst: true
                            )
                        } else {
                            PermissionService.openScreenRecordingSettings()
                        }
                    }
                }
            }

            if !state.hasInputMonitoringPermission {
                Button("Request Input Monitoring…") {
                    Task {
                        await PermissionService.requestInputMonitoringFromMenu()
                    }
                }
            }

            Button("Settings…") {
                openWindow(id: "settings")
                SettingsWindowPresenter.bringToFront()
            }
            .keyboardShortcut(",", modifiers: .command)

            Divider()

            Button("Quit Snap Snap") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
    }

    private var recordingControlsDisabled: Bool {
        fullScreenRecorder.isActive
            || measurementSession.isSelectionRecordingActive
            || regionRecorder.isActive
    }
}

private extension AppShortcut {
    var swiftUIShortcut: KeyboardShortcut? {
        guard let keyEquivalent else { return nil }
        var eventModifiers: SwiftUI.EventModifiers = []
        if modifiers.contains(.control) { eventModifiers.insert(.control) }
        if modifiers.contains(.option) { eventModifiers.insert(.option) }
        if modifiers.contains(.shift) { eventModifiers.insert(.shift) }
        if modifiers.contains(.command) { eventModifiers.insert(.command) }
        return KeyboardShortcut(keyEquivalent, modifiers: eventModifiers)
    }

    private var keyEquivalent: KeyEquivalent? {
        switch Int(keyCode) {
        case kVK_Return: return .return
        case kVK_Tab: return .tab
        case kVK_Space: return .space
        case kVK_Delete: return .delete
        case kVK_ForwardDelete: return .deleteForward
        case kVK_Home: return .home
        case kVK_End: return .end
        case kVK_PageUp: return .pageUp
        case kVK_PageDown: return .pageDown
        case kVK_LeftArrow: return .leftArrow
        case kVK_RightArrow: return .rightArrow
        case kVK_DownArrow: return .downArrow
        case kVK_UpArrow: return .upArrow
        default:
            guard keyLabel.count == 1, let character = keyLabel.lowercased().first else {
                return nil
            }
            return KeyEquivalent(character)
        }
    }
}

@MainActor
private enum SettingsWindowPresenter {
    private static let windowTitle = "Snap Snap Settings"
    private static let maximumAttempts = 10

    static func bringToFront(attempt: Int = 0) {
        if let window = NSApp.windows.first(where: { $0.title == windowTitle }) {
            SnapApplicationActivation.restoreBackgroundSettingsWindow()
            NSApp.activate(ignoringOtherApps: true)
            SettingsFocus.presentWindow(window)
            return
        }

        guard attempt < maximumAttempts else {
            SnapLog.warning(.session, "settings window was not created in time")
            return
        }

        DispatchQueue.main.async {
            bringToFront(attempt: attempt + 1)
        }
    }
}
