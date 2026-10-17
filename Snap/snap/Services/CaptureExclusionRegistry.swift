//
//  CaptureExclusionRegistry.swift
//  snap
//

import AppKit
import ScreenCaptureKit

@MainActor
final class CaptureExclusionRegistry {
    static let shared = CaptureExclusionRegistry()

    enum WindowRole {
        case protected
        case previewVisual
    }

    private let windows = NSHashTable<NSWindow>.weakObjects()
    private let previewVisualWindows = NSHashTable<NSWindow>.weakObjects()
    /// Windows that asked for `.none`; debug settings may still expose them.
    private let screenSharingHiddenWindows = NSHashTable<NSWindow>.weakObjects()

    private init() {}

    func register(_ window: NSWindow, role: WindowRole = .protected) {
        let isNewWindow = !windows.contains(window)
        let isNewPreviewVisual = role == .previewVisual
            && !previewVisualWindows.contains(window)
        windows.add(window)
        if role == .previewVisual {
            previewVisualWindows.add(window)
            screenSharingHiddenWindows.add(window)
            updateSharingType(for: window)
        }
        guard isNewWindow || isNewPreviewVisual else { return }
        notifyCaptureExclusionsChanged(for: window)
    }

    func applySharingType(_ sharingType: NSWindow.SharingType, to window: NSWindow) {
        if sharingType == .none {
            screenSharingHiddenWindows.add(window)
        } else {
            screenSharingHiddenWindows.remove(window)
        }
        updateSharingType(for: window)
    }

    func capturePreferencesDidChange() {
        screenSharingHiddenWindows.allObjects.forEach(updateSharingType)
        RegionRecorder.shared.captureExclusionsDidChange()
    }

    var windowNumbers: Set<Int> {
        Set(validWindowIDs.map(Int.init))
    }

    func windows(in content: SCShareableContent) -> [SCWindow] {
        let ids = validWindowIDs
        return content.windows.filter { ids.contains($0.windowID) }
    }

    /// AppKit can briefly expose `-1` for framework-owned windows such as a
    /// newly created status item. ScreenCaptureKit IDs are unsigned, so ignore
    /// non-capturable/transient values instead of trapping while converting.
    private var validWindowIDs: Set<CGWindowID> {
        Set(windows.allObjects.compactMap { window in
            if MotionSettings.shared.capturesPreviewVisuals,
               previewVisualWindows.contains(window) {
                return nil
            }
            let number = window.windowNumber
            guard number > 0 else { return nil }
            return CGWindowID(exactly: number)
        })
    }

    private func updateSharingType(for window: NSWindow) {
        guard screenSharingHiddenWindows.contains(window) else {
            window.sharingType = .readOnly
            return
        }
        let settings = MotionSettings.shared
        let isExposed = settings.exposesWindowsToScreenSharing
            || (settings.capturesPreviewVisuals && previewVisualWindows.contains(window))
        window.sharingType = isExposed ? .readOnly : .none
    }

    private func notifyCaptureExclusionsChanged(for window: NSWindow) {
        RegionRecorder.shared.captureExclusionsDidChange()
        HeldMeasurementTracker.shared.captureExclusionsDidChange()
        DispatchQueue.main.async { [weak window] in
            guard window?.isVisible == true else { return }
            RegionRecorder.shared.captureExclusionsDidChange()
            HeldMeasurementTracker.shared.captureExclusionsDidChange()
        }
    }

}
