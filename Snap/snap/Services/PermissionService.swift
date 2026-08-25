//
//  PermissionService.swift
//  snap
//
//  Launch permission bootstrap:
//  1. Screen Recording first (system sheet if needed). First-time grants often
//     require quit + relaunch before capture APIs work.
//  2. Input Monitoring after Screen Recording is granted — needed to see ⌘V
//     / paste in other apps so the latest preview can dismiss. A first-time
//     grant relaunches this process so the global key monitor actually works.
//  3. Accessibility only after Input Monitoring is resolved (granted or
//     denied) so the typical first-run path does not stack three dialogs.
//

import ApplicationServices
import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import IOKit.hidsystem
import ScreenCaptureKit

@MainActor
enum PermissionService {
    /// Pause so a Screen Recording sheet is not still animating when the next
    /// permission prompt appears.
    private static let permissionPromptSettleNanoseconds: UInt64 = 600_000_000

    private static var hasRequestedInputMonitoring = false
    private static var hasRequestedAccessibility = false
    private static var isRelaunchingForInputMonitoring = false
    private static var permissionRefreshTimer: Timer?

    // MARK: - Launch bootstrap

    /// Ordered permission setup for cold launch (and equivalent restarts).
    ///
    /// - Screen Recording always runs first.
    /// - Input Monitoring and Accessibility wait until Screen Recording is
    ///   already granted on this process, so the first install does not stack
    ///   dialogs before the user restarts for capture.
    static func bootstrapLaunchPermissions() async {
        let screenOK = await requestScreenRecordingOnLaunch()
        refreshInputMonitoringPermissionState()
        refreshAccessibilityPermissionState()
        startPermissionRefresh()

        if relaunchIfInputMonitoringGrantedAfterLaunch(reason: "granted during launch") {
            return
        }

        guard screenOK else {
            SnapLog.info(
                .session,
                "Input Monitoring and Accessibility deferred until Screen Recording is granted "
                    + "(typical first launch → grant capture → quit → relaunch)"
            )
            return
        }

        await requestRemainingPermissionsAfterScreenRecordingReady(settleFirst: true)
    }

    /// Continue the Screen → Input Monitoring → Accessibility chain after a
    /// refresh (Settings return, periodic poll, or a newly granted Screen Recording).
    static func handlePermissionRefresh() async {
        guard !isRelaunchingForInputMonitoring else { return }

        let screenBefore = AppState.shared.hasScreenPermission
        refreshPermissionState()
        let screenAfter = AppState.shared.hasScreenPermission

        if relaunchIfInputMonitoringGrantedAfterLaunch(reason: "permission granted") {
            return
        }

        guard screenAfter else { return }

        if !screenBefore {
            await ScreenCaptureService.shared.invalidateColorPickerFilters()
            await ScreenCaptureService.shared.prepareColorPickerFilters()
        }

        let shouldRequestInputMonitoring = !isInputMonitoringTrusted
            && !isInputMonitoringDenied
            && !hasRequestedInputMonitoring
        let shouldRequestAccessibility = !isAccessibilityTrusted
            && !hasRequestedAccessibility
            && (isInputMonitoringTrusted || isInputMonitoringDenied)
        guard !screenBefore || shouldRequestInputMonitoring || shouldRequestAccessibility else {
            return
        }

        await requestRemainingPermissionsAfterScreenRecordingReady(settleFirst: !screenBefore)
    }

    /// Call only when Screen Recording is known good for this process.
    /// Requests Input Monitoring (and relaunches if it was just granted), then
    /// Accessibility once Input Monitoring is granted or denied.
    static func requestRemainingPermissionsAfterScreenRecordingReady(
        settleFirst: Bool
    ) async {
        guard AppState.shared.hasScreenPermission || CGPreflightScreenCaptureAccess() else {
            SnapLog.info(.session, "Later permissions skipped — Screen Recording not ready")
            return
        }
        guard !isRelaunchingForInputMonitoring else { return }

        if settleFirst {
            // Avoid overlapping system permission UI with the Screen Recording sheet.
            try? await Task.sleep(nanoseconds: permissionPromptSettleNanoseconds)
        }

        guard await requestInputMonitoringIfNeeded() else { return }
        requestAccessibilityIfNeeded()
    }

    /// Kept for call sites that already know capture works and only need the
    /// rest of the launch chain (Input Monitoring, then Accessibility).
    static func requestAccessibilityAfterScreenRecordingReady() async {
        await requestRemainingPermissionsAfterScreenRecordingReady(settleFirst: true)
    }

    /// Re-read TCC-style flags into `AppState` (e.g. after returning from Settings).
    static func refreshPermissionState() {
        let screenOK = CGPreflightScreenCaptureAccess()
        if screenOK != AppState.shared.hasScreenPermission {
            AppState.shared.hasScreenPermission = screenOK
            SnapLog.info(.session, "Screen Recording state refreshed: \(screenOK)")
        }
        refreshInputMonitoringPermissionState()
        refreshAccessibilityPermissionState()
    }

    static func startPermissionRefresh() {
        guard permissionRefreshTimer == nil else { return }
        permissionRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in
                await handlePermissionRefresh()
            }
        }
    }

    static func stopPermissionRefresh() {
        permissionRefreshTimer?.invalidate()
        permissionRefreshTimer = nil
    }

    private static func refreshAccessibilityPermissionState() {
        let trusted = AXIsProcessTrusted()
        guard trusted != AppState.shared.hasAccessibilityPermission else { return }
        AppState.shared.hasAccessibilityPermission = trusted
        SnapLog.info(.session, "Accessibility state refreshed: \(trusted)")
    }

    private static func refreshInputMonitoringPermissionState() {
        let trusted = isInputMonitoringTrusted
        guard trusted != AppState.shared.hasInputMonitoringPermission else { return }
        AppState.shared.hasInputMonitoringPermission = trusted
        SnapLog.info(.session, "Input Monitoring state refreshed: \(trusted)")
    }

    // MARK: - Screen Recording

    /// Always run at launch (and when the user picks “Request Screen Recording…”):
    /// 1. `CGRequestScreenCaptureAccess` — shows the system sheet when status is not determined.
    /// 2. Lightweight SCShareableContent probe — confirms real capture access.
    @discardableResult
    static func requestScreenRecordingOnLaunch() async -> Bool {
        SnapLog.info(.session, "requesting Screen Recording permission…")

        // Triggers the official TCC prompt when not yet determined / after reset.
        let requested = CGRequestScreenCaptureAccess()
        let preflight = CGPreflightScreenCaptureAccess()
        SnapLog.info(.session, "CGRequestScreenCaptureAccess=\(requested) CGPreflightScreenCaptureAccess=\(preflight)")

        // Also hit ScreenCaptureKit so macOS associates SCK usage with this binary.
        var scOK = false
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            scOK = true
            SnapLog.info(.session, "SCShareableContent probe OK")
        } catch {
            SnapLog.warning(.session, "SCShareableContent probe failed: \(error.localizedDescription)")
        }

        let granted = preflight || requested || scOK
        AppState.shared.hasScreenPermission = granted

        if !granted {
            SnapLog.warning(.session, "Screen Recording not granted — open System Settings if the sheet was dismissed")
            // Secondary nudge: deep-link is available from the menu bar item.
        } else {
            SnapLog.info(.session, "Screen Recording granted")
            await ScreenCaptureService.shared.prepareColorPickerFilters()
        }
        return granted
    }

    static func openScreenRecordingSettings() {
        // macOS Ventura+ privacy pane for Screen Recording
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.Privacy.ScreenCapture",
        ]
        for s in candidates {
            if let url = URL(string: s) {
                NSWorkspace.shared.open(url)
                return
            }
        }
    }

    // MARK: - Microphone

    static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            SnapLog.info(.capture, "Microphone access granted=\(granted)")
            return granted
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    // MARK: - Input Monitoring

    /// Whether this process may listen to keyboard events in other apps.
    static var isInputMonitoringTrusted: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    static var isInputMonitoringDenied: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeDenied
    }

    /// Menu / Settings entry point. Prompts if still undetermined, otherwise
    /// opens the Input Monitoring pane so the user can enable Snap.
    static func requestInputMonitoringFromMenu() async {
        refreshInputMonitoringPermissionState()
        if isInputMonitoringTrusted {
            return
        }

        hasRequestedInputMonitoring = true
        SnapLog.info(.session, "requesting Input Monitoring from menu…")
        let granted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        refreshInputMonitoringPermissionState()
        if granted || isInputMonitoringTrusted {
            relaunchForInputMonitoring(reason: "menu request returned granted")
            return
        }
        if isInputMonitoringDenied {
            openInputMonitoringSettings()
        }
    }

    /// Returns `true` when later launch prompts (Accessibility) may continue.
    /// Returns `false` when we are waiting on the Input Monitoring prompt or
    /// have started a relaunch so the listen-event grant takes effect.
    @discardableResult
    private static func requestInputMonitoringIfNeeded() async -> Bool {
        refreshInputMonitoringPermissionState()
        if isInputMonitoringTrusted {
            if relaunchIfInputMonitoringGrantedAfterLaunch(
                reason: "granted after this process started"
            ) {
                return false
            }
            SnapLog.info(.session, "Input Monitoring already granted")
            return true
        }
        if isInputMonitoringDenied {
            SnapLog.info(
                .session,
                "Input Monitoring denied — paste-to-dismiss only works while Snap is focused"
            )
            return true
        }
        if hasRequestedInputMonitoring {
            SnapLog.info(.session, "Input Monitoring still pending — Accessibility deferred")
            return false
        }

        hasRequestedInputMonitoring = true
        SnapLog.info(
            .session,
            "requesting Input Monitoring (Screen Recording already granted on this launch)…"
        )
        let granted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        refreshInputMonitoringPermissionState()
        if granted || isInputMonitoringTrusted {
            relaunchForInputMonitoring(reason: "request returned granted")
            return false
        }
        if isInputMonitoringDenied {
            SnapLog.info(.session, "Input Monitoring denied after request")
            return true
        }

        SnapLog.info(.session, "Input Monitoring prompt pending — Accessibility deferred")
        return false
    }

    /// Global key monitors installed before an IM grant stay deaf. If this
    /// process started untrusted and IM is now granted, relaunch.
    @discardableResult
    private static func relaunchIfInputMonitoringGrantedAfterLaunch(reason: String) -> Bool {
        guard isInputMonitoringTrusted,
              !AppState.shared.launchedWithInputMonitoringPermission else {
            return false
        }
        relaunchForInputMonitoring(reason: reason)
        return true
    }

    private static func relaunchForInputMonitoring(reason: String) {
        guard !isRelaunchingForInputMonitoring else { return }
        isRelaunchingForInputMonitoring = true
        stopPermissionRefresh()

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.createsNewApplicationInstance = true
        SnapLog.info(
            .session,
            "relaunching after Input Monitoring permission transition; reason=\(reason)"
        )

        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL,
            configuration: configuration
        ) { runningApplication, error in
            DispatchQueue.main.async {
                if let error {
                    SnapLog.error(
                        .session,
                        "could not relaunch after Input Monitoring permission transition: \(error.localizedDescription)"
                    )
                    isRelaunchingForInputMonitoring = false
                    HotkeyManager.shared.start()
                    startPermissionRefresh()
                    return
                }

                SnapLog.info(
                    .session,
                    "replacement app instance launched; processIdentifier=\(runningApplication?.processIdentifier ?? 0); terminating current instance"
                )
                NSApp.terminate(nil)
            }
        }
    }

    static func openInputMonitoringSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ListenEvent",
            "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.Privacy.ListenEvent",
        ]
        for s in candidates {
            if let url = URL(string: s) {
                NSWorkspace.shared.open(url)
                return
            }
        }
    }

    // MARK: - Accessibility

    /// Whether this process is a trusted Accessibility client (`AXIsProcessTrusted`).
    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    private static func requestAccessibilityIfNeeded() {
        refreshAccessibilityPermissionState()
        if isAccessibilityTrusted {
            SnapLog.info(.session, "Accessibility already trusted")
            return
        }
        guard !hasRequestedAccessibility else { return }

        hasRequestedAccessibility = true
        SnapLog.info(
            .session,
            "requesting Accessibility (Screen Recording already granted on this launch)…"
        )
        _ = ensureAccessibility(promptIfNeeded: true)
        refreshAccessibilityPermissionState()
    }

    /// Ensures Accessibility trust. When `promptIfNeeded` is true and the process
    /// is not trusted, passes `kAXTrustedCheckOptionPrompt` so macOS can show
    /// the system consent UI (async; return value reflects current trust only).
    @discardableResult
    static func ensureAccessibility(promptIfNeeded: Bool) -> Bool {
        if AXIsProcessTrusted() {
            AppState.shared.hasAccessibilityPermission = true
            return true
        }
        guard promptIfNeeded else {
            AppState.shared.hasAccessibilityPermission = false
            return false
        }

        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        AppState.shared.hasAccessibilityPermission = trusted
        SnapLog.info(
            .session,
            "Accessibility trust after prompt request=\(trusted) "
                + "(system dialog may still be pending)"
        )
        return trusted
    }

    static func openAccessibilitySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.Privacy.Accessibility",
        ]
        for s in candidates {
            if let url = URL(string: s) {
                NSWorkspace.shared.open(url)
                return
            }
        }
    }
}
