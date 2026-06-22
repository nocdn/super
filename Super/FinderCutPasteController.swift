import AppKit
import ApplicationServices

final class FinderCutPasteController {
    private let monitor = KeyboardShortcutMonitor()
    private var cutItemPaths: [String] = []
    private var cutPasteboardChangeCount = 0
    private var pendingCutCaptureWorkItem: DispatchWorkItem?
    private var isPastingCutItems = false

    init() {
        monitor.delegate = self
        SuperLog.info("FinderCutPasteController initialized")
    }

    func setEnabled(_ isEnabled: Bool) {
        SuperLog.info("FinderCutPasteController.setEnabled(\(isEnabled))")

        if isEnabled {
            monitor.start()
        } else {
            monitor.stop()
            clearCutState()
        }
    }

    private var hasCurrentCutItems: Bool {
        !cutItemPaths.isEmpty && NSPasteboard.general.changeCount == cutPasteboardChangeCount
    }

    private func clearCutState(clearPasteboard: Bool = false) {
        pendingCutCaptureWorkItem?.cancel()
        pendingCutCaptureWorkItem = nil
        isPastingCutItems = false

        SuperLog.info("clearing cut state; previousItemCount=\(cutItemPaths.count); clearPasteboard=\(clearPasteboard); pasteboardChangeCount=\(NSPasteboard.general.changeCount); expectedChangeCount=\(cutPasteboardChangeCount)")
        cutItemPaths = []
        cutPasteboardChangeCount = 0

        if clearPasteboard {
            NSPasteboard.general.clearContents()
        }
    }

    private func filePathsOnPasteboard() -> [String] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        let urls = NSPasteboard.general.readObjects(
            forClasses: [NSURL.self],
            options: options
        ) as? [URL] ?? []

        return urls.map(\.path)
    }

    private func captureCutPasteboard(
        baselineChangeCount: Int,
        attempt: Int = 1
    ) {
        let pasteboard = NSPasteboard.general
        let currentChangeCount = pasteboard.changeCount
        let filePaths = filePathsOnPasteboard()

        SuperLog.info("capturing Finder copy pasteboard for cut; attempt=\(attempt); baselineChangeCount=\(baselineChangeCount); currentChangeCount=\(currentChangeCount); fileCount=\(filePaths.count); filePaths=\(filePaths.joined(separator: " | "))")

        if currentChangeCount != baselineChangeCount, !filePaths.isEmpty {
            cutItemPaths = filePaths
            cutPasteboardChangeCount = currentChangeCount
            SuperLog.info("cut state stored from Finder copy pasteboard; itemCount=\(cutItemPaths.count); pasteboardChangeCount=\(cutPasteboardChangeCount)")
            return
        }

        guard attempt < 16 else {
            clearCutState(clearPasteboard: true)
            SuperLog.error("Finder Command-X could not capture any file URLs from the pasteboard")
            return
        }

        scheduleCutPasteboardCapture(
            baselineChangeCount: baselineChangeCount,
            attempt: attempt + 1
        )
    }

    private func scheduleCutPasteboardCapture(
        baselineChangeCount: Int,
        attempt: Int
    ) {
        pendingCutCaptureWorkItem?.cancel()

        let workItem = DispatchWorkItem { [weak self] in
            self?.captureCutPasteboard(
                baselineChangeCount: baselineChangeCount,
                attempt: attempt
            )
        }

        pendingCutCaptureWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: workItem)
    }
}

extension FinderCutPasteController: KeyboardShortcutMonitorDelegate {
    var canPasteCutItems: Bool {
        hasCurrentCutItems
    }

    func handleCutShortcut() {
        SuperLog.info("handling Finder Command-X cut shortcut")
        clearCutState(clearPasteboard: true)

        let baselineChangeCount = NSPasteboard.general.changeCount
        SuperLog.info("posting native Finder Command-C to populate pasteboard for cut; baselineChangeCount=\(baselineChangeCount)")
        KeyboardShortcutSynthesizer.postCommandKey(keyCode: KeyCode.c)
        scheduleCutPasteboardCapture(
            baselineChangeCount: baselineChangeCount,
            attempt: 1
        )
    }

    func handlePasteShortcut() {
        SuperLog.info("handling Finder Command-V paste shortcut; cutItemCount=\(cutItemPaths.count); pasteboardChangeCount=\(NSPasteboard.general.changeCount); expectedChangeCount=\(cutPasteboardChangeCount)")

        guard !isPastingCutItems else {
            SuperLog.info("paste shortcut consumed because a Finder move is already in progress")
            return
        }

        guard hasCurrentCutItems else {
            SuperLog.info("paste shortcut ignored because there is no current cut state")
            clearCutState()
            return
        }

        isPastingCutItems = true
        SuperLog.info("posting native Finder Option-Command-V to move cut items; itemCount=\(cutItemPaths.count); filePaths=\(cutItemPaths.joined(separator: " | "))")
        KeyboardShortcutSynthesizer.postCommandKey(
            keyCode: KeyCode.v,
            flags: [.maskCommand, .maskAlternate]
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.clearCutState(clearPasteboard: true)
            SuperLog.info("cleared cut state after native Finder move command")
        }
    }
}

protocol KeyboardShortcutMonitorDelegate: AnyObject {
    var canPasteCutItems: Bool { get }

    func handleCutShortcut()
    func handlePasteShortcut()
}

final class KeyboardShortcutMonitor {
    weak var delegate: KeyboardShortcutMonitorDelegate?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var authorizationRetryTimer: Timer?
    private var authorizationRetryCount = 0

    func start() {
        SuperLog.info("KeyboardShortcutMonitor.start requested")

        guard eventTap == nil else {
            SuperLog.info("KeyboardShortcutMonitor.start ignored because event tap is already installed")
            return
        }

        let accessibilityTrusted = isAccessibilityTrusted(promptIfNeeded: true)
        let listenEventAccess = hasListenEventAccess(promptIfNeeded: true)
        SuperLog.info("keyboard permission check; accessibilityTrusted=\(accessibilityTrusted); listenEventAccess=\(listenEventAccess)")

        guard accessibilityTrusted, listenEventAccess else {
            SuperLog.error("keyboard monitor cannot start until Accessibility and Input Monitoring permissions are granted")
            scheduleAuthorizationRetry()
            return
        }

        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: keyboardEventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            SuperLog.error("CGEvent.tapCreate returned nil; accessibilityTrusted=\(AXIsProcessTrusted()); listenEventAccess=\(CGPreflightListenEventAccess())")
            scheduleAuthorizationRetry()
            return
        }

        guard let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0) else {
            SuperLog.error("CFMachPortCreateRunLoopSource returned nil for the keyboard event tap")
            return
        }

        self.eventTap = eventTap
        self.runLoopSource = runLoopSource

        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        SuperLog.info("keyboard event tap installed and enabled")
    }

    func stop() {
        SuperLog.info("KeyboardShortcutMonitor.stop requested")

        authorizationRetryTimer?.invalidate()
        authorizationRetryTimer = nil
        authorizationRetryCount = 0

        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            SuperLog.info("keyboard event tap run loop source removed")
        }

        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            SuperLog.info("keyboard event tap disabled")
        }

        runLoopSource = nil
        eventTap = nil
    }

    private func isAccessibilityTrusted(promptIfNeeded: Bool) -> Bool {
        if promptIfNeeded {
            let promptOption = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [promptOption: true] as CFDictionary

            return AXIsProcessTrustedWithOptions(options)
        }

        return AXIsProcessTrusted()
    }

    private func hasListenEventAccess(promptIfNeeded: Bool) -> Bool {
        if CGPreflightListenEventAccess() {
            return true
        }

        guard promptIfNeeded else {
            return false
        }

        SuperLog.info("requesting Input Monitoring permission for keyboard event listening")
        return CGRequestListenEventAccess()
    }

    private func scheduleAuthorizationRetry() {
        guard authorizationRetryTimer == nil else {
            SuperLog.info("authorization retry timer already scheduled")
            return
        }

        authorizationRetryCount = 0
        SuperLog.info("scheduling keyboard authorization retry timer")

        authorizationRetryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }

            self.authorizationRetryCount += 1
            let accessibilityTrusted = self.isAccessibilityTrusted(promptIfNeeded: false)
            let listenEventAccess = self.hasListenEventAccess(promptIfNeeded: false)

            if self.authorizationRetryCount == 1 || self.authorizationRetryCount.isMultiple(of: 10) {
                SuperLog.info("keyboard authorization retry; attempt=\(self.authorizationRetryCount); accessibilityTrusted=\(accessibilityTrusted); listenEventAccess=\(listenEventAccess)")
            }

            guard accessibilityTrusted, listenEventAccess else {
                return
            }

            timer.invalidate()
            self.authorizationRetryTimer = nil
            self.authorizationRetryCount = 0
            SuperLog.info("keyboard permissions granted; starting keyboard monitor")
            self.start()
        }
    }

    fileprivate func handle(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            SuperLog.error("keyboard event tap was disabled by the system; type=\(type.rawValue); reenabling")
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        case .keyDown:
            break
        default:
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        guard flags.contains(.maskCommand),
              !flags.contains(.maskAlternate),
              !flags.contains(.maskControl),
              !flags.contains(.maskSecondaryFn) else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == KeyCode.x || keyCode == KeyCode.v else {
            return Unmanaged.passUnretained(event)
        }

        let frontmostApplication = NSWorkspace.shared.frontmostApplication
        let frontBundleIdentifier = frontmostApplication?.bundleIdentifier ?? "unknown"
        let frontApplicationName = frontmostApplication?.localizedName ?? "unknown"
        SuperLog.info("command shortcut observed; keyCode=\(keyCode); frontApplication=\(frontApplicationName); frontBundleIdentifier=\(frontBundleIdentifier); flagsRawValue=\(flags.rawValue)")

        guard frontBundleIdentifier == "com.apple.finder" else {
            SuperLog.info("command shortcut passed through because Finder is not frontmost")
            return Unmanaged.passUnretained(event)
        }

        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if isAutorepeat {
            SuperLog.info("Finder command shortcut repeat consumed without action; keyCode=\(keyCode)")
            return nil
        }

        switch keyCode {
        case KeyCode.x:
            SuperLog.info("Command-X consumed for Finder cut")
            let delegate = delegate
            DispatchQueue.main.async {
                delegate?.handleCutShortcut()
            }
            return nil
        case KeyCode.v:
            let delegate = delegate
            let canPasteCutItems = delegate?.canPasteCutItems == true
            SuperLog.info("Command-V observed in Finder; canPasteCutItems=\(canPasteCutItems)")
            guard canPasteCutItems else {
                return Unmanaged.passUnretained(event)
            }

            SuperLog.info("Command-V consumed for Finder move")
            DispatchQueue.main.async {
                delegate?.handlePasteShortcut()
            }
            return nil
        default:
            return Unmanaged.passUnretained(event)
        }
    }
}

private enum KeyCode {
    static let c: Int64 = 8
    static let x: Int64 = 7
    static let v: Int64 = 9
}

private enum KeyboardShortcutSynthesizer {
    static func postCommandKey(
        keyCode: Int64,
        flags: CGEventFlags = .maskCommand
    ) {
        SuperLog.info("posting synthetic keyboard shortcut; keyCode=\(keyCode); flagsRawValue=\(flags.rawValue)")

        post(keyCode: CGKeyCode(keyCode), keyDown: true, flags: flags)
        post(keyCode: CGKeyCode(keyCode), keyDown: false, flags: flags)
    }

    private static func post(
        keyCode: CGKeyCode,
        keyDown: Bool,
        flags: CGEventFlags
    ) {
        guard let event = CGEvent(
            keyboardEventSource: nil,
            virtualKey: keyCode,
            keyDown: keyDown
        ) else {
            SuperLog.error("could not create synthetic keyboard event; keyCode=\(keyCode); keyDown=\(keyDown)")
            return
        }

        event.flags = flags
        event.post(tap: .cghidEventTap)
    }
}

private func keyboardEventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }

    let monitor = Unmanaged<KeyboardShortcutMonitor>
        .fromOpaque(userInfo)
        .takeUnretainedValue()

    return monitor.handle(proxy: proxy, type: type, event: event)
}
