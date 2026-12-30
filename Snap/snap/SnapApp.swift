//
//  SnapApp.swift
//  snap
//
//  Menu-bar-only design measurement utility.
//

import AppKit
import CoreGraphics
import SharedUI
import SwiftUI

@main
enum SnapMain {
    static func main() {
        // Started by Snap itself to read text: no menu bar icon, no shortcuts.
        TextRecognitionHelper.runIfRequested { image, mode in
            try TextRecognitionService.recognizedLines(
                in: image,
                recognitionMode: mode == OCRRecognitionMode.fast.rawValue ? .fast : .accurate
            )
        }
        SnapApp.main()
    }
}

struct SnapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var state = AppState.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
        } label: {
            Label {
                Text("Snap Snap")
            } icon: {
                Image(systemName: "scope")
            }
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
#if DEBUG
        if ProcessInfo.processInfo.environment["SNAP_TEST_HELD_MEASUREMENT_EDITS"] == "1" {
            Task { @MainActor in
                do {
                    try await MeasurementSession.shared.runHeldMeasurementEditRegression()
                    print("Held measurement session regression passed")
                    exit(0)
                } catch {
                    fputs("Held measurement session regression failed: \(error)\n", stderr)
                    exit(1)
                }
            }
            return
        }
        if EdgeDetectorHarness.isRequested {
            do {
                try EdgeDetectorHarness.run()
            } catch {
                fputs("edge harness: \(error.localizedDescription)\n", stderr)
            }
            NSApp.terminate(nil)
            return
        }
#endif

        // Published builds check their appcast for updates (Docs/releases.md).
        AppUpdater.shared.start()

        // The editor's windows are there to pick colours from, like any app's.
        CaptureViewerWindowController.onEditorWindowsChange = { numbers in
            Task {
                await ScreenCaptureService.shared.setIncludedWindowNumbers(numbers)
                if AppState.shared.hasScreenPermission {
                    await ScreenCaptureService.shared.prepareColorPickerFilters()
                }
            }
        }

        // The viewer's Measure crop tightens as a measure-mode selection does,
        // at the tolerance measuring starts with.
        CaptureViewerWindowController.measureCrop = { image, unitRect in
            let tolerance = AppSettings.shared.initialMeasurementTolerance
            return await CropEdgeDetection.shared.shrinkWrap(unitRect, in: image, tolerance: tolerance)
        }

        // ⌘C on a crop in the viewer delivers it as a fresh capture: the
        // flash, the corner preview and the clipboard, as any capture does.
        CaptureViewerWindowController.onCapture = { image, sourceFrame, title in
            Task { @MainActor in
                do {
                    try await ScreenshotDeliveryService.deliver(
                        image,
                        from: sourceFrame,
                        capturedContent: CapturedContentInfo(appName: nil, windowTitle: title),
                        forceCopyToClipboard: true
                    )
                    SnapLog.info(.capture, "viewer crop copied \(image.width)×\(image.height)")
                } catch {
                    SnapLog.error(.capture, "viewer crop copy failed: \(error.localizedDescription)")
                }
            }
        }

        // Agent / accessory app — no Dock icon, no main window.
        NSApp.setActivationPolicy(.accessory)
        _ = AppSettings.shared
        SnapLog.info(.session, "Snap Snap launched — menu bar only. Filter Console by subsystem \(SnapLog.subsystem)")
        FrontmostAppTracker.shared.start()
        HotkeyManager.shared.start()

        // Screen Recording first; Input Monitoring then Accessibility once
        // capture is granted (usually the relaunch after Screen Recording).
        Task {
            await PermissionService.bootstrapLaunchPermissions()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
#if DEBUG
        if ProcessInfo.processInfo.environment["SNAP_TEST_HELD_MEASUREMENT_EDITS"] == "1" { return }
#endif
        // Re-check when returning from System Settings so the menu state updates
        // and the Screen → Input Monitoring → Accessibility chain can continue.
        Task {
            await PermissionService.handlePermissionRefresh()
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        SnapApplicationActivation.restoreBackgroundSettingsWindow()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        Task {
            await ScreenCaptureService.shared.invalidateColorPickerFilters()
            if AppState.shared.hasScreenPermission {
                await ScreenCaptureService.shared.prepareColorPickerFilters()
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        // Finder's Markup item opens photos and videos in the editor.
        for request in urls.compactMap(FinderMarkupRequest.parse) {
            SnapLog.info(.capture, "Finder markup requested: \(request.sourceURLs.count) item(s)")
            Task { @MainActor in
                await CaptureViewerWindowController.open(files: request.sourceURLs)
            }
        }
        FinderConversionRequestHandler.shared.handle(urls)
    }

    func applicationWillTerminate(_ notification: Notification) {
        PermissionService.stopPermissionRefresh()
        ColorSamplerService.shared.cancel()
        HotkeyManager.shared.stop()
        AppState.shared.stopMeasuring()
        RecordingStopStatusItem.shared.hide()
        // Best-effort finalize so an in-flight full-screen capture is not left open.
        Task { @MainActor in
            await FullScreenRecordingService.shared.stopIfNeeded()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Clicking the app in Finder just focuses the menu extra; never open a window.
        return false
    }
}

@MainActor
enum SnapApplicationActivation {
    private static var backgroundSettingsWindow: NSWindow?

    static func activateForTransientUI(ignoringOtherApps: Bool = false) {
        // Keep Settings out until Snap resigns so it cannot become the main
        // window and block restoration of the previously active application.
        if backgroundSettingsWindow == nil,
           let settingsWindow = NSApp.windows.first(where: {
               $0.title == "Snap Snap Settings"
                   && $0.isVisible
                   && !$0.isMiniaturized
                   && (!NSApp.isActive || !$0.isKeyWindow)
           }) {
            settingsWindow.orderOut(nil)
            backgroundSettingsWindow = settingsWindow
        }

        if ignoringOtherApps {
            NSApp.activate(ignoringOtherApps: true)
        } else {
            NSApp.activate()
        }
    }

    static func restoreBackgroundSettingsWindow() {
        guard let settingsWindow = backgroundSettingsWindow else { return }
        backgroundSettingsWindow = nil
        guard !settingsWindow.isKeyWindow,
              !settingsWindow.isMiniaturized else { return }
        settingsWindow.orderBack(nil)
    }
}
