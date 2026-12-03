//
//  HotkeyManager.swift
//  snap
//
//  Permission-free Carbon hotkeys plus local/global NSEvent command monitors.
//

import AppKit
import SharedUI
import Carbon.HIToolbox
import Foundation

@MainActor
final class HotkeyManager {
    static let shared = HotkeyManager()

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var appResignObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?
    /// Finder is in front, where the open-in-editor shortcut opens what's
    /// selected.
    private var finderIsFrontmost = false
    private var carbonEventHandler: EventHandlerRef?
    private var configuredHotKeys: [AppShortcutAction: EventHotKeyRef] = [:]
    private var areaRecaptureHotKey: EventHotKeyRef?
    private var lineBreakToggleHotKey: EventHotKeyRef?
    private var alternateRecordingFormatHotKey: EventHotKeyRef?
    private var configuredActionSuppressedForAlternate: AppShortcutAction?
    private var escapeHotKey: EventHotKeyRef?
    private var previewQuickLookHotKey: EventHotKeyRef?
    private var previewRenameHotKey: EventHotKeyRef?
    /// Opens the corner previews in the editor; registered only while
    /// there are previews, so it isn't taken from other apps otherwise.
    private var previewEditorHotKey: EventHotKeyRef?
    private var toleranceUpHotKey: EventHotKeyRef?
    private var toleranceDownHotKey: EventHotKeyRef?
    private var postSelectionHotKeys: [UInt32: EventHotKeyRef] = [:]
#if DEBUG
    private var customConversionTestHotKey: EventHotKeyRef?
#endif
    private var measurementNeedsEscape = false
    private var previewNeedsEscape = false
    /// A focused capture viewer handles Escape itself (tool, then window),
    /// so corner previews stop claiming it globally while one is key.
    private var captureViewerIsKey = false
    private var previewQuickLookEnabled = false
    private var previewRenaming = false
    private var nativeFileDragActive = false
    private var nativeMenuActive = false
    private var toleranceAdjustmentEnabled = false
    private var postSelectionShortcutsEnabled = false
    private var nativeSystemSelectorDepth = 0
    private var lastPostSelectionHotKeyTime: [UInt32: TimeInterval] = [:]
    private var lastHandledEscapeTime: TimeInterval = -1
    private var isStarted = false
    private var isRecordingShortcut = false
    private var xRayKeyHeld = false
    private var yRayKeyHeld = false

    private static let carbonSignature: OSType = 0x534E4150 // "SNAP"
    private static let escapeHotKeyID: UInt32 = 2
    private static let toleranceUpHotKeyID: UInt32 = 7
    private static let toleranceDownHotKeyID: UInt32 = 8
    private static let previewQuickLookHotKeyID: UInt32 = 17
    private static let postSelectionCopyHotKeyID: UInt32 = 10
    private static let postSelectionRecordHotKeyID: UInt32 = 11
    private static let postSelectionSaveHotKeyID: UInt32 = 12
    private static let postSelectionAnnotatedHotKeyID: UInt32 = 13
    private static let areaRecaptureHotKeyID: UInt32 = 22
    /// Not one of AppShortcutAction's IDs (1–25), which are matched first.
    private static let lineBreakToggleHotKeyID: UInt32 = 26
#if DEBUG
    private static let customConversionTestHotKeyID: UInt32 = 21
#endif

    private init() {}

    func start() {
        stop()
        isStarted = true
        installCarbonEventHandler()
        registerConfiguredHotKeys()
#if DEBUG
        registerCustomConversionTestHotKey()
#endif
        // Global monitor does not receive events when this app is active; local covers that.
        globalMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged]
        ) { [weak self] event in
            let eventType = event.type
            let keyCode = event.keyCode
            let modifierFlags = event.modifierFlags
            let characters = event.charactersIgnoringModifiers
            let isARepeat = event.isARepeat
            let eventCopy = event.copy() as? NSEvent
            Task { @MainActor in
                guard let self else { return }
                if eventType == .keyDown, Self.isPasteKey(
                    keyCode: keyCode,
                    modifierFlags: modifierFlags,
                    charactersIgnoringModifiers: characters
                ) {
                    self.handlePasteKey(isARepeat: isARepeat)
                    return
                }
                if let eventCopy {
                    _ = self.handle(eventCopy, isGlobal: true)
                }
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged]
        ) { [weak self] event in
            if self?.handle(event, isGlobal: false) == true {
                return nil
            }
            return event
        }
        finderIsFrontmost = FinderSelection.isFrontmost
        updatePreviewEditorRegistration()
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let isFinder = app?.bundleIdentifier == FinderSelection.bundleIdentifier
            MainActor.assumeIsolated {
                guard let self, self.finderIsFrontmost != isFinder else { return }
                self.finderIsFrontmost = isFinder
                self.updatePreviewEditorRegistration()
            }
        }
        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetMeasurementRayKeys()
            }
        }
    }

    func stop() {
        isStarted = false
        isRecordingShortcut = false
        measurementNeedsEscape = false
        previewNeedsEscape = false
        previewQuickLookEnabled = false
        previewRenaming = false
        nativeFileDragActive = false
        nativeMenuActive = false
        resetMeasurementRayKeys()
        toleranceAdjustmentEnabled = false
        postSelectionShortcutsEnabled = false
        updateEscapeRegistration()
        updatePreviewQuickLookRegistration()
        updatePreviewEditorRegistration()
        updateToleranceRegistration()
        updatePostSelectionShortcutRegistration()
        updateAlternateRecordingFormatRegistration()
#if DEBUG
        unregisterCustomConversionTestHotKey()
#endif
        unregisterConfiguredHotKeys()

        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let appResignObserver {
            NotificationCenter.default.removeObserver(appResignObserver)
            self.appResignObserver = nil
        }
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
            self.appActivationObserver = nil
        }
        finderIsFrontmost = false
        if let carbonEventHandler {
            RemoveEventHandler(carbonEventHandler)
            self.carbonEventHandler = nil
        }
    }

    /// A bare Escape registered through Carbon remains reliable even when
    /// another application owns keyboard focus and Input Monitoring has just
    /// been reset. It is registered only while measurement or a preview needs
    /// it, so Escape behaves normally everywhere else.
    func setEscapeEnabled(_ enabled: Bool) {
        measurementNeedsEscape = enabled
        updateEscapeRegistration()
    }

    func setCaptureViewerKey(_ isKey: Bool) {
        guard captureViewerIsKey != isKey else { return }
        captureViewerIsKey = isKey
        updateEscapeRegistration()
    }

    private var previewClaimsEscape: Bool {
        (previewNeedsEscape && !captureViewerIsKey) || captureToolbarShown
    }
    /// The capture toolbar is up; Escape closes it.
    private var captureToolbarShown = false

    func setCaptureToolbarShown(_ shown: Bool) {
        guard captureToolbarShown != shown else { return }
        captureToolbarShown = shown
        updateEscapeRegistration()
    }

    func setPreviewEscapeEnabled(_ enabled: Bool) {
        previewNeedsEscape = enabled
        updateEscapeRegistration()
        updatePreviewEditorRegistration()
    }

    func setPreviewQuickLookEnabled(_ enabled: Bool) {
        guard previewQuickLookEnabled != enabled else { return }
        previewQuickLookEnabled = enabled
        updatePreviewQuickLookRegistration()
    }

    func setPreviewRenaming(_ active: Bool) {
        guard previewRenaming != active else { return }
        previewRenaming = active
        updatePreviewQuickLookRegistration()
        updatePreviewEditorRegistration()
        updateEscapeRegistration()
        updateToleranceRegistration()
        updatePostSelectionShortcutRegistration()
    }

    /// A native selector owns Escape while active. Keep Snap's Carbon and event
    /// monitor paths out of the way, then restore registration from current state.
    func withNativeSystemSelectorActive<T>(
        _ body: () async throws -> T
    ) async rethrows -> T {
        nativeSystemSelectorDepth += 1
        updateEscapeRegistration()
        defer {
            nativeSystemSelectorDepth -= 1
            updateEscapeRegistration()
        }
        return try await body()
    }

    func setNativeFileDragActive(_ active: Bool) {
        guard nativeFileDragActive != active else { return }
        nativeFileDragActive = active
        updateEscapeRegistration()
    }

    @discardableResult
    func setNativeMenuActive(_ active: Bool) -> Bool {
        nativeMenuActive = active
        updateEscapeRegistration()
        if active {
            return escapeHotKey == nil
        }
        return !EscapeHotKeyPolicy.shouldRegister(
            nativeSystemSelectorDepth: nativeSystemSelectorDepth,
            nativeFileDragActive: nativeFileDragActive,
            nativeMenuActive: nativeMenuActive,
            measurementNeedsEscape: measurementNeedsEscape,
            previewNeedsEscape: previewClaimsEscape
        ) || escapeHotKey != nil
    }

    func resetMeasurementRayKeys() {
        xRayKeyHeld = false
        yRayKeyHeld = false
        MeasurementSession.shared.setVisibleRayAxes(.both, animated: false)
    }

    func setToleranceAdjustmentEnabled(_ enabled: Bool) {
        toleranceAdjustmentEnabled = enabled
        updateToleranceRegistration()
    }

    func setPostSelectionShortcutsEnabled(_ enabled: Bool) {
        guard postSelectionShortcutsEnabled != enabled else { return }
        postSelectionShortcutsEnabled = enabled
        updatePostSelectionShortcutRegistration()
    }

    func shortcutsDidChange() {
        guard isStarted else { return }
        unregisterAlternateRecordingFormatHotKey()
        unregisterConfiguredHotKeys()
        if let previewRenameHotKey { UnregisterEventHotKey(previewRenameHotKey) }
        previewRenameHotKey = nil
        if let previewEditorHotKey { UnregisterEventHotKey(previewEditorHotKey) }
        previewEditorHotKey = nil
        if !isRecordingShortcut {
            registerConfiguredHotKeys()
        }
        updateAlternateRecordingFormatRegistration()
        updatePreviewQuickLookRegistration()
        updatePreviewEditorRegistration()
    }

    func recordingStateDidChange() {
        guard isStarted else { return }
        updatePostSelectionShortcutRegistration()
        updateAlternateRecordingFormatRegistration()
    }

    func setShortcutRecordingActive(_ active: Bool) {
        guard isRecordingShortcut != active else { return }
        isRecordingShortcut = active
        if active {
            unregisterConfiguredHotKeys()
            updateAlternateRecordingFormatRegistration()
        } else if isStarted {
            registerConfiguredHotKeys()
            updateAlternateRecordingFormatRegistration()
        }
        updatePreviewQuickLookRegistration()
        updatePreviewEditorRegistration()
    }

    private func updateToleranceRegistration() {
        if toleranceAdjustmentEnabled && !previewRenaming {
            if toleranceUpHotKey == nil {
                toleranceUpHotKey = registerCarbonHotKey(
                    keyCode: UInt32(kVK_UpArrow),
                    modifiers: 0,
                    id: Self.toleranceUpHotKeyID,
                    label: "↑ tolerance"
                )
            }
            if toleranceDownHotKey == nil {
                toleranceDownHotKey = registerCarbonHotKey(
                    keyCode: UInt32(kVK_DownArrow),
                    modifiers: 0,
                    id: Self.toleranceDownHotKeyID,
                    label: "↓ tolerance"
                )
            }
        } else {
            if let toleranceUpHotKey {
                UnregisterEventHotKey(toleranceUpHotKey)
                self.toleranceUpHotKey = nil
            }
            if let toleranceDownHotKey {
                UnregisterEventHotKey(toleranceDownHotKey)
                self.toleranceDownHotKey = nil
            }
        }
    }

    private func updatePreviewQuickLookRegistration() {
        if isStarted && previewQuickLookEnabled && !previewRenaming && !isRecordingShortcut {
            if previewQuickLookHotKey == nil {
                previewQuickLookHotKey = registerCarbonHotKey(
                    keyCode: UInt32(kVK_Space), modifiers: 0,
                    id: Self.previewQuickLookHotKeyID, label: "Space preview Quick Look"
                )
            }
            if previewRenameHotKey == nil,
               let shortcut = AppSettings.shared.renamePreviewShortcut {
                previewRenameHotKey = registerCarbonHotKey(
                    keyCode: shortcut.keyCode, modifiers: shortcut.carbonModifiers,
                    id: AppShortcutAction.renamePreview.hotKeyID,
                    label: "\(shortcut.displayString) preview rename"
                )
            }
        } else {
            if let previewQuickLookHotKey { UnregisterEventHotKey(previewQuickLookHotKey) }
            if let previewRenameHotKey { UnregisterEventHotKey(previewRenameHotKey) }
            previewQuickLookHotKey = nil
            previewRenameHotKey = nil
        }
    }

    /// While any corner preview is up (and not being renamed), or Finder is
    /// in front.
    private func updatePreviewEditorRegistration() {
        if isStarted && (previewNeedsEscape || finderIsFrontmost) && !previewRenaming && !isRecordingShortcut {
            guard previewEditorHotKey == nil,
                  let shortcut = AppSettings.shared.openPreviewsInEditorShortcut else { return }
            installCarbonEventHandler()
            previewEditorHotKey = registerCarbonHotKey(
                keyCode: shortcut.keyCode, modifiers: shortcut.carbonModifiers,
                id: AppShortcutAction.openPreviewsInEditor.hotKeyID,
                label: "\(shortcut.displayString) open previews in editor"
            )
        } else if let previewEditorHotKey {
            UnregisterEventHotKey(previewEditorHotKey)
            self.previewEditorHotKey = nil
        }
    }

    private func updateEscapeRegistration() {
        if !previewRenaming && EscapeHotKeyPolicy.shouldRegister(
            nativeSystemSelectorDepth: nativeSystemSelectorDepth,
            nativeFileDragActive: nativeFileDragActive,
            nativeMenuActive: nativeMenuActive,
            measurementNeedsEscape: measurementNeedsEscape,
            previewNeedsEscape: previewClaimsEscape
        ) {
            guard escapeHotKey == nil else { return }
            installCarbonEventHandler()

            var registeredHotKey: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(
                signature: Self.carbonSignature,
                id: Self.escapeHotKeyID
            )
            let status = RegisterEventHotKey(
                UInt32(kVK_Escape),
                0,
                hotKeyID,
                GetApplicationEventTarget(),
                OptionBits(kEventHotKeyNoOptions),
                &registeredHotKey
            )

            guard status == noErr, let registeredHotKey else {
                SnapLog.error(.hotkey, "could not register Escape; status=\(status)")
                return
            }
            escapeHotKey = registeredHotKey
            SnapLog.info(.hotkey, "Escape registered for active Snap UI")
        } else if let escapeHotKey {
            let status = UnregisterEventHotKey(escapeHotKey)
            guard status == noErr else {
                SnapLog.error(.hotkey, "could not unregister Escape; status=\(status)")
                return
            }
            self.escapeHotKey = nil
            SnapLog.info(.hotkey, "Escape unregistered")
        }
    }

    private func updatePostSelectionShortcutRegistration() {
        var shortcuts: [(UInt32, UInt32, UInt32, String)] = []
        if postSelectionShortcutsEnabled && !previewRenaming {
            shortcuts = [
                (Self.postSelectionCopyHotKeyID, UInt32(kVK_ANSI_C), UInt32(cmdKey), "⌘C selection capture"),
                (Self.postSelectionSaveHotKeyID, UInt32(kVK_ANSI_S), UInt32(cmdKey), "⌘S selection capture"),
                (
                    Self.postSelectionAnnotatedHotKeyID,
                    UInt32(kVK_ANSI_S),
                    UInt32(cmdKey | shiftKey),
                    "⌘⇧S annotated selection capture"
                ),
            ]
            if PostSelectionShortcutPolicy.enablesRecordShortcut(
                postSelectionShortcutsEnabled: postSelectionShortcutsEnabled,
                isSelectionRecordingActive: MeasurementSession.shared.isSelectionRecordingActive
            ) {
                shortcuts.insert(
                    (
                        Self.postSelectionRecordHotKeyID,
                        UInt32(kVK_ANSI_R),
                        UInt32(cmdKey),
                        "⌘R selection recording"
                    ),
                    at: 1
                )
            }
        }

        let desiredIDs = Set(shortcuts.map(\.0))
        let staleIDs = postSelectionHotKeys.keys.filter { !desiredIDs.contains($0) }
        for id in staleIDs {
            if let hotKey = postSelectionHotKeys.removeValue(forKey: id) {
                UnregisterEventHotKey(hotKey)
            }
            lastPostSelectionHotKeyTime[id] = nil
        }

        for (id, keyCode, modifiers, label) in shortcuts where postSelectionHotKeys[id] == nil {
            if let hotKey = registerCarbonHotKey(
                keyCode: keyCode,
                modifiers: modifiers,
                id: id,
                label: label
            ) {
                postSelectionHotKeys[id] = hotKey
            }
        }
    }

    fileprivate func handleCarbonHotKey(_ event: EventRef?) -> OSStatus {
        guard let event else { return noErr }

        var eventHotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &eventHotKeyID
        )
        guard status == noErr,
              eventHotKeyID.signature == Self.carbonSignature else {
            return status == noErr ? OSStatus(eventNotHandledErr) : status
        }
        guard !previewRenaming else { return noErr }
        if let action = AppShortcutAction.allCases.first(where: { $0.hotKeyID == eventHotKeyID.id }) {
            if nativeSystemSelectorDepth > 0,
               !(ColorSamplerService.shared.isActive && action.canRunWhilePickingColor) {
                return noErr
            }
            perform(action)
            return noErr
        }
        guard nativeSystemSelectorDepth == 0 else { return noErr }

        switch eventHotKeyID.id {
#if DEBUG
        case Self.customConversionTestHotKeyID:
            presentCustomConversionTestWindow()
#endif
        case Self.escapeHotKeyID:
            if nativeSystemSelectorDepth > 0 || !handleEscapePress() {
                return OSStatus(eventNotHandledErr)
            }
        case Self.toleranceUpHotKeyID:
            MeasurementSession.shared.makeToleranceMoreLenient()
        case Self.toleranceDownHotKeyID:
            MeasurementSession.shared.makeToleranceStricter()
        case Self.previewQuickLookHotKeyID:
            if !ScreenshotPreviewController.shared.quickLookInteractedPreview() {
                return OSStatus(eventNotHandledErr)
            }
        case Self.postSelectionCopyHotKeyID,
             Self.postSelectionRecordHotKeyID,
             Self.postSelectionSaveHotKeyID,
             Self.postSelectionAnnotatedHotKeyID:
            performPostSelectionHotKey(eventHotKeyID.id)
        case Self.areaRecaptureHotKeyID:
            guard !ColorSamplerService.shared.isActive else {
                NSSound.beep()
                return noErr
            }
            SnapLog.info(.hotkey, "Option variant repeated last area capture")
            Task { await SystemScreenshotService.recaptureLastSelectionToClipboard() }
        case Self.lineBreakToggleHotKeyID:
            SnapLog.info(.hotkey, "Option variant recognizing text with the other line breaks")
            Task { await SystemScreenshotService.recognizeSelectionToClipboard(togglesLineBreaks: true) }
        default:
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }

    private func performPostSelectionHotKey(_ id: UInt32) {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastPostSelectionHotKeyTime[id], now - last < 0.35 {
            return
        }
        lastPostSelectionHotKeyTime[id] = now
        let state = AppState.shared
        guard state.isShowingRestoredSelection,
              !MeasurementSession.shared.isFinalizingSelectionRecording else { return }

        switch id {
        case Self.postSelectionCopyHotKeyID:
            if state.isRecordingSelection || MeasurementSession.shared.isStartingSelectionRecording {
                Task { await MeasurementSession.shared.stopSelectionRecording(destination: .copy) }
            } else {
                Task { await MeasurementSession.shared.captureSelectionToClipboard() }
            }
        case Self.postSelectionRecordHotKeyID:
            guard !MeasurementSession.shared.isSelectionRecordingActive else { return }
            Task { await MeasurementSession.shared.startSelectionRecording() }
        case Self.postSelectionSaveHotKeyID:
            if state.isRecordingSelection || MeasurementSession.shared.isStartingSelectionRecording {
                Task {
                    await MeasurementSession.shared.stopSelectionRecording(
                        destination: .save
                    )
                }
            } else {
                Task { await MeasurementSession.shared.captureCurrent(style: .cleanAsset) }
            }
        case Self.postSelectionAnnotatedHotKeyID:
            Task { await MeasurementSession.shared.captureCurrent(style: .withMeasurements) }
        default:
            break
        }
    }

    /// Carbon hotkeys and NSEvent monitors can both observe the same physical
    /// Escape press. Coalesce that duplicate delivery so the two-stage measure
    /// dismissal never advances twice from a single key press.
    private func handleEscapePress() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastHandledEscapeTime < 0.12 {
            return true
        }

        if CaptureToolbarController.shared.handleEscape() {
            lastHandledEscapeTime = now
            SnapLog.info(.hotkey, "Escape closed the capture toolbar")
            return true
        }
        if AppState.shared.isShowingRestoredSelection {
            lastHandledEscapeTime = now
            MeasurementSession.shared.handleEscape()
            SnapLog.info(.hotkey, "Escape dismissed restored selection")
            return true
        }
        if ScreenshotPreviewController.shared.dismissIfPresented() {
            lastHandledEscapeTime = now
            SnapLog.info(.hotkey, "Escape dismissed preview")
            return true
        }
        if AppState.shared.hasActiveMeasurementUI {
            lastHandledEscapeTime = now
            MeasurementSession.shared.handleEscape()
            SnapLog.info(.hotkey, "Escape advanced measure dismissal")
            return true
        }
        return false
    }

    private func registerConfiguredHotKeys() {
        guard configuredHotKeys.isEmpty, !isRecordingShortcut else { return }
        installCarbonEventHandler()
        for action in AppShortcutAction.allCases where !action.isRegisteredOnDemand {
            registerConfiguredHotKey(action)
        }
        registerAreaRecaptureHotKey()
        registerLineBreakToggleHotKey()
    }

    /// Recognize Text plus Option: OCR with the other line-break setting.
    private func registerLineBreakToggleHotKey() {
        guard lineBreakToggleHotKey == nil,
              let shortcut = AppSettings.shared.recognizeTextShortcut?.lineBreakToggleVariant
        else { return }
        guard AppSettings.shared.actionUsingShortcut(shortcut, excluding: .recognizeText) == nil,
              shortcut != AppSettings.shared.screenshotSelectionShortcut?.areaRecaptureVariant else {
            SnapLog.warning(
                .hotkey,
                "\(shortcut.displayString) other line breaks conflicts with another shortcut"
            )
            return
        }
        lineBreakToggleHotKey = registerCarbonHotKey(
            keyCode: shortcut.keyCode,
            modifiers: shortcut.carbonModifiers,
            id: Self.lineBreakToggleHotKeyID,
            label: "\(shortcut.displayString) recognize text, other line breaks"
        )
    }

    private func registerConfiguredHotKey(_ action: AppShortcutAction) {
        guard !action.isRegisteredOnDemand,
              configuredHotKeys[action] == nil,
              let shortcut = AppSettings.shared.shortcut(for: action) else { return }
        guard !Self.isReservedMeasurementHistoryShortcut(shortcut) else {
            SnapLog.warning(.hotkey, "\(shortcut.displayString) is reserved for measurement history")
            return
        }
        guard let hotKey = registerCarbonHotKey(
            keyCode: shortcut.keyCode,
            modifiers: shortcut.carbonModifiers,
            id: action.hotKeyID,
            label: "\(shortcut.displayString) \(action.title)"
        ) else { return }
        configuredHotKeys[action] = hotKey
    }

    private func registerAreaRecaptureHotKey() {
        guard areaRecaptureHotKey == nil,
              let shortcut = AppSettings.shared.screenshotSelectionShortcut?.areaRecaptureVariant
        else { return }
        guard AppSettings.shared.actionUsingShortcut(
            shortcut,
            excluding: .screenshotSelection
        ) == nil else {
            SnapLog.warning(
                .hotkey,
                "\(shortcut.displayString) repeat last area conflicts with another shortcut"
            )
            return
        }
        areaRecaptureHotKey = registerCarbonHotKey(
            keyCode: shortcut.keyCode,
            modifiers: shortcut.carbonModifiers,
            id: Self.areaRecaptureHotKeyID,
            label: "\(shortcut.displayString) repeat last area capture"
        )
    }

    private func updateAlternateRecordingFormatRegistration() {
        let isRecording = FullScreenRecordingService.shared.isCapturing
            || MeasurementSession.shared.isRecordingSelection
        if isStarted, isRecording, !isRecordingShortcut {
            guard alternateRecordingFormatHotKey == nil,
                  let shortcut = AppSettings.shared.alternateRecordingFormatShortcut else { return }
            guard !Self.isReservedMeasurementHistoryShortcut(shortcut) else {
                SnapLog.warning(
                    .hotkey,
                    "\(shortcut.displayString) is reserved for measurement history"
                )
                return
            }
            if let conflictingAction = configuredHotKeys.keys.first(where: {
                AppSettings.shared.shortcut(for: $0) == shortcut
            }), let hotKey = configuredHotKeys.removeValue(forKey: conflictingAction) {
                UnregisterEventHotKey(hotKey)
                configuredActionSuppressedForAlternate = conflictingAction
            }
            alternateRecordingFormatHotKey = registerCarbonHotKey(
                keyCode: shortcut.keyCode,
                modifiers: shortcut.carbonModifiers,
                id: AppShortcutAction.alternateRecordingFormat.hotKeyID,
                label: "\(shortcut.displayString) alternate recording format"
            )
            if alternateRecordingFormatHotKey == nil {
                restoreConfiguredHotKeySuppressedForAlternate()
            }
        } else {
            unregisterAlternateRecordingFormatHotKey()
        }
    }

    private func unregisterAlternateRecordingFormatHotKey() {
        if let alternateRecordingFormatHotKey {
            UnregisterEventHotKey(alternateRecordingFormatHotKey)
            self.alternateRecordingFormatHotKey = nil
        }
        restoreConfiguredHotKeySuppressedForAlternate()
    }

    private func restoreConfiguredHotKeySuppressedForAlternate() {
        guard let action = configuredActionSuppressedForAlternate else { return }
        configuredActionSuppressedForAlternate = nil
        guard isStarted, !isRecordingShortcut else { return }
        registerConfiguredHotKey(action)
    }

    private func unregisterConfiguredHotKeys() {
        if let areaRecaptureHotKey {
            UnregisterEventHotKey(areaRecaptureHotKey)
            self.areaRecaptureHotKey = nil
        }
        if let lineBreakToggleHotKey {
            UnregisterEventHotKey(lineBreakToggleHotKey)
            self.lineBreakToggleHotKey = nil
        }
        for hotKey in configuredHotKeys.values {
            UnregisterEventHotKey(hotKey)
        }
        configuredHotKeys.removeAll()
    }

#if DEBUG
    private func registerCustomConversionTestHotKey() {
        guard customConversionTestHotKey == nil else { return }
        customConversionTestHotKey = registerCarbonHotKey(
            keyCode: UInt32(kVK_ANSI_C),
            modifiers: UInt32(cmdKey | optionKey | controlKey),
            id: Self.customConversionTestHotKeyID,
            label: "⌃⌥⌘C custom conversion test window"
        )
    }

    private func unregisterCustomConversionTestHotKey() {
        guard let customConversionTestHotKey else { return }
        UnregisterEventHotKey(customConversionTestHotKey)
        self.customConversionTestHotKey = nil
    }

    private func presentCustomConversionTestWindow() {
        Task {
            let sourceURL = await Task.detached(priority: .userInitiated) {
                Self.latestVideoInDownloads()
            }.value
            guard let sourceURL else {
                NSSound.beep()
                SnapLog.warning(.hotkey, "⌃⌥⌘C found no video in Downloads")
                return
            }
            SnapLog.info(
                .hotkey,
                "⌃⌥⌘C opening custom conversion for \(sourceURL.lastPathComponent)"
            )
            FinderCustomConversionWindowController.shared.present(
                sourceURLs: [sourceURL]
            )
        }
    }

    private nonisolated static func latestVideoInDownloads() -> URL? {
        let fileManager = FileManager.default
        guard let downloadsURL = fileManager.urls(
            for: .downloadsDirectory,
            in: .userDomainMask
        ).first else { return nil }

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .addedToDirectoryDateKey,
            .creationDateKey,
            .contentModificationDateKey,
        ]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: downloadsURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let latest = urls.compactMap { url -> (url: URL, date: Date)? in
            guard FinderMediaConversionService.kind(for: url) == .video,
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            let date = values.addedToDirectoryDate
                ?? values.creationDate
                ?? values.contentModificationDate
                ?? .distantPast
            return (url, date)
        }
        .max { lhs, rhs in lhs.date < rhs.date }
        return latest?.url
    }
#endif

    private func perform(_ action: AppShortcutAction) {
        let shortcut = AppSettings.shared.shortcut(for: action)?.displayString ?? "Unassigned"
        SnapLog.info(.hotkey, "\(shortcut) \(action.title)")
        switch action {
        case .toggleMeasure:
            AppState.shared.toggleMeasuring()
        case .restoreLastMeasurement:
            AppState.shared.restoreLastMeasurement()
        case .screenshotScreen:
            Task { await SystemScreenshotService.captureScreenToClipboard() }
        case .screenshotSelection:
            Task { await SystemScreenshotService.captureSelectionToClipboard() }
        case .screenshotWindow:
            Task { await SystemScreenshotService.captureActiveWindowToClipboard() }
        case .screenshotPage:
            Task { await SystemScreenshotService.captureBrowserPageToClipboard() }
        case .screenshotFullPage:
            Task { await SystemScreenshotService.captureBrowserFullPageToClipboard() }
        case .selectionRecording:
            Task { await SelectionRecordingService.selectAndStart() }
        case .fullScreenRecording:
            if AppState.shared.isRecordingScreen {
                Task { await FullScreenRecordingService.shared.stop() }
            } else {
                Task { await FullScreenRecordingService.shared.start() }
            }
        case .alternateRecordingFormat:
            let format = (
                RegionRecorder.shared.currentRecordingFormat
                    ?? AppSettings.shared.recordingFormat
            ).alternate
            if AppState.shared.isRecordingScreen {
                Task {
                    await FullScreenRecordingService.shared.stop(outputFormat: format)
                }
            } else if MeasurementSession.shared.isRecordingSelection {
                Task {
                    await MeasurementSession.shared.stopSelectionRecording(
                        outputFormat: format
                    )
                }
            }
        case .recognizeText:
            Task { await SystemScreenshotService.recognizeSelectionToClipboard() }
        case .pickColor:
            ColorSamplerService.shared.pickColor()
        case .renamePreview:
            _ = ScreenshotPreviewController.shared.renameInteractedPreview()
        case .openPreviewsInEditor:
            // In Finder, what's selected there; otherwise the corner previews.
            let selection = FinderSelection.isFrontmost ? FinderSelection.selectedMedia() : []
            if !selection.isEmpty {
                Task { await CaptureViewerWindowController.open(files: selection) }
            } else if !ScreenshotPreviewController.shared.openAllInViewer() {
                NSSound.beep()
            }
        case .toggleCaptureToolbar:
            CaptureToolbarController.shared.toggle()
        }
    }

    private func registerCarbonHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        id: UInt32,
        label: String
    ) -> EventHotKeyRef? {
        var registeredHotKey: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.carbonSignature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &registeredHotKey
        )
        guard status == noErr, let registeredHotKey else {
            SnapLog.error(.hotkey, "could not register \(label); status=\(status)")
            return nil
        }
        SnapLog.info(.hotkey, "\(label) registered")
        return registeredHotKey
    }

    private func installCarbonEventHandler() {
        guard carbonEventHandler == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var installedHandler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            snapHotKeyEventHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &installedHandler
        )
        guard status == noErr, let installedHandler else {
            SnapLog.error(.hotkey, "could not install Carbon handler; status=\(status)")
            return
        }
        carbonEventHandler = installedHandler
    }

    @discardableResult
    private func handle(_ event: NSEvent, isGlobal: Bool) -> Bool {
        // Let the native filename editor receive letters, spaces, Escape,
        // clipboard commands, undo, and selection/navigation keys unchanged.
        guard !previewRenaming else { return false }
        if event.type == .flagsChanged {
            MeasurementSession.shared.handleHeldMeasurementOptionFlags(
                event.modifierFlags,
                allowsEditing: allowsHeldMeasurementEditing
            )
            updateVisibleRayAxes(modifierFlags: event.modifierFlags)
            return false
        }
        if event.type == .keyUp {
            return updateMeasurementRayKey(event, isHeld: false)
        }
        guard event.type == .keyDown else { return false }
        guard !isRecordingShortcut, nativeSystemSelectorDepth == 0 else { return false }
        let state = AppState.shared
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.keyCode
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if key == UInt16(kVK_Escape) {
            let fileDragWasActive = ScreenshotPreviewController.shared.isNativeFileDragActive
            let handled = handleEscapePress()
            return fileDragWasActive ? false : handled
        }

        // ⌘V / paste: dismiss the preview that was just copied. Never consume
        // the event — the frontmost app still needs to receive the paste.
        if Self.isPasteKey(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers
        ) {
            handlePasteKey(isARepeat: event.isARepeat)
            return false
        }

        // A full-display recording does not run inside measure mode, so handle
        // its copy-and-save shortcut before the measurement-only key commands.
        if key == UInt16(kVK_ANSI_S),
           flags == .command,
           state.isRecordingScreen {
            guard !event.isARepeat else { return true }
            Task {
                await FullScreenRecordingService.shared.stop(destination: .save)
            }
            return true
        }

        // Measure mode's configured shortcut is registered through Carbon so
        // it works without Input Monitoring.
        guard state.hasActiveMeasurementUI else { return false }

        if key == UInt16(kVK_ANSI_Z), flags == .command {
            guard !isGlobal else { return false }
            guard !event.isARepeat else { return true }
            _ = state.undoMeasurementEdit()
            return true
        }

        if key == UInt16(kVK_ANSI_Y), flags == .command {
            guard !isGlobal else { return false }
            guard !event.isARepeat else { return true }
            _ = state.redoMeasurementEdit()
            return true
        }

        if updateMeasurementRayKey(event, isHeld: true) {
            return true
        }

        let isSelectionCaptureShortcut = flags.contains(.command)
            && [UInt16(kVK_ANSI_C), UInt16(kVK_ANSI_S)].contains(key)
        if MeasurementSession.shared.isFinalizingSelectionRecording,
           isSelectionCaptureShortcut {
            return true
        }

        // H — horizontal guide
        if chars == "h" && flags.isEmpty {
            if let p = state.overlayFrame?.cursorGlobal {
                let screen = ScreenGeometry.screen(containing: p)
                state.addGuide(orientation: .horizontal, at: p, displayID: screen?.displayID ?? CGMainDisplayID())
            }
            return true
        }

        // V — vertical guide
        if chars == "v" && flags.isEmpty {
            if let p = state.overlayFrame?.cursorGlobal {
                let screen = ScreenGeometry.screen(containing: p)
                state.addGuide(orientation: .vertical, at: p, displayID: screen?.displayID ?? CGMainDisplayID())
            }
            return true
        }

        if (chars == "x" || chars == "y") && flags == .shift {
            return true
        }

        // Shift+H / Shift+V — hold distance
        if chars == "h" && flags == .shift {
            state.holdHorizontalDistance()
            return true
        }
        if chars == "v" && flags == .shift {
            state.holdVerticalDistance()
            return true
        }

        // B — hold current box
        if chars == "b" && flags.isEmpty {
            state.holdCurrentBox()
            return true
        }

        // ⌘C — copy selection screenshot, or stop an active recording to the clipboard
        if key == UInt16(kVK_ANSI_C), flags == .command {
            if state.isRecordingSelection || MeasurementSession.shared.isStartingSelectionRecording {
                guard !event.isARepeat else { return true }
                Task { await MeasurementSession.shared.stopSelectionRecording(destination: .copy) }
                return true
            }
            guard MeasurementSession.shared.hasCommittedSelection else { return false }
            Task { await MeasurementSession.shared.captureSelectionToClipboard() }
            return true
        }

        // ⌘R starts a committed selection recording. Once recording begins,
        // the shortcut is unregistered and passes through to the active app.
        if key == UInt16(kVK_ANSI_R), flags == .command {
            guard !MeasurementSession.shared.isSelectionRecordingActive else { return false }
            guard !event.isARepeat else { return true }
            guard MeasurementSession.shared.hasCommittedSelection else { return false }
            Task { await MeasurementSession.shared.startSelectionRecording() }
            return true
        }

        // ⌘S — copy + save an active recording, otherwise capture current bounds.
        if key == UInt16(kVK_ANSI_S), flags == .command {
            if state.isRecordingSelection || MeasurementSession.shared.isStartingSelectionRecording {
                guard !event.isARepeat else { return true }
                Task {
                    await MeasurementSession.shared.stopSelectionRecording(
                        destination: .save
                    )
                }
                return true
            }
            Task { await MeasurementSession.shared.captureCurrent(style: .cleanAsset) }
            return true
        }

        // ⌘⇧S — screenshot with measurement overlay
        if key == UInt16(kVK_ANSI_S), flags == [.command, .shift] {
            Task { await MeasurementSession.shared.captureCurrent(style: .withMeasurements) }
            return true
        }

        // R — force refresh screen buffer
        if chars == "r" && flags.isEmpty {
            guard MeasurementSessionPolicy.shouldHandleManualRefresh(
                isLiveMeasurementActive: MeasurementSession.shared.isLiveMeasurementActive
            ) else { return false }
            MeasurementSession.shared.forceRefreshScreenBuffer()
            return true
        }

        // G — clear guides
        if chars == "g" && flags == .shift {
            state.clearGuides()
            return true
        }

        // ⌫ — clear held measurements
        if key == UInt16(kVK_Delete) || key == UInt16(kVK_ForwardDelete) {
            state.clearHeldMeasurements()
            return true
        }

        return false
    }

    var allowsHeldMeasurementEditing: Bool {
        !previewRenaming && !isRecordingShortcut && nativeSystemSelectorDepth == 0 && !nativeMenuActive
    }

    private func updateMeasurementRayKey(_ event: NSEvent, isHeld: Bool) -> Bool {
        guard AppState.shared.hasActiveMeasurementUI,
              MeasurementSession.shared.isLiveMeasurementActive else { return false }
        let key = event.charactersIgnoringModifiers?.lowercased()
        guard key == "x" || key == "y" else { return false }

        if key == "x" {
            xRayKeyHeld = isHeld
        } else {
            yRayKeyHeld = isHeld
        }
        updateVisibleRayAxes(modifierFlags: event.modifierFlags)
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return flags.subtracting(.option).isEmpty
    }

    private func updateVisibleRayAxes(modifierFlags: NSEvent.ModifierFlags) {
        guard AppState.shared.hasActiveMeasurementUI,
              MeasurementSession.shared.isLiveMeasurementActive else { return }
        let flags = modifierFlags.intersection([.command, .option, .control, .shift])
        let allowsAxisHold = flags.subtracting(.option).isEmpty
        let axes = MeasurementRayAxes(
            xKeyHeld: allowsAxisHold && xRayKeyHeld,
            yKeyHeld: allowsAxisHold && yRayKeyHeld
        )
        MeasurementSession.shared.setVisibleRayAxes(axes, animated: true)
    }

    private func handlePasteKey(isARepeat: Bool) {
        guard !previewRenaming, !isARepeat, AppSettings.shared.dismissPreviewAfterPaste else { return }
        if ScreenshotPreviewController.shared.dismissPreviewAfterPaste() {
            SnapLog.info(.hotkey, "paste dismissed latest preview")
        }
    }

    static func isReservedPasteShortcut(_ shortcut: AppShortcut) -> Bool {
        isPasteKey(
            keyCode: UInt16(shortcut.keyCode),
            modifierFlags: shortcut.modifiers,
            charactersIgnoringModifiers: shortcut.keyLabel
        )
    }

    static func isReservedMeasurementHistoryShortcut(_ shortcut: AppShortcut) -> Bool {
        shortcut.isMeasurementHistoryShortcut
    }

    /// Standard paste (⌘V) and Paste and Match Style (⌘⇧V / ⌘⌥⇧V).
    /// Prefer the produced character so layout-specific V still works; fall
    /// back to the ANSI V key only when the event has no characters.
    private static func isPasteKey(
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        charactersIgnoringModifiers: String?
    ) -> Bool {
        let flags = modifierFlags.intersection([.command, .shift, .option, .control])
        guard flags.contains(.command), !flags.contains(.control) else { return false }
        let extras = flags.subtracting(.command)
        guard extras.isEmpty || extras == .shift || extras == [.option, .shift] else {
            return false
        }
        if let chars = charactersIgnoringModifiers?.lowercased(), !chars.isEmpty {
            return chars == "v"
        }
        return keyCode == UInt16(kVK_ANSI_V)
    }
}

private let snapHotKeyEventHandler: EventHandlerUPP = { _, event, userData in
    guard let userData else { return noErr }
    let manager = Unmanaged<HotkeyManager>
        .fromOpaque(userData)
        .takeUnretainedValue()
    return manager.handleCarbonHotKey(event)
}
