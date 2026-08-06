//
//  DualCommandHotkeyMonitor.swift
//  testing-chat
//
//  Global left ⌘ + right ⌘ hotkey.
//
//  Carbon RegisterEventHotKey cannot express "both Command keys only".
//  We use:
//  1) NSEvent local + global monitors
//  2) CGEventTap when Accessibility is granted
//
//  Detection: device-dependent side bits when present; otherwise keyCode
//  54/55 state tracking with .command used as a hard resync.
//

import AppKit
import ApplicationServices
import Observation

@MainActor
@Observable
final class DualCommandHotkeyMonitor {
    private(set) var isOverlayVisible = false
    private(set) var isAccessibilityTrusted = false
    private(set) var isEventTapInstalled = false
    private(set) var lastStatusMessage = "Not started"

    var onOverlayVisibilityChange: ((Bool) -> Void)?

    private let detector = DualCommandDetector()
    private var trustPollTimer: Timer?
    private var localMonitor: Any?
    private var globalMonitor: Any?

    func start() {
        HotkeyLogger.log("Monitor.start() begin. logFile=\(HotkeyLogger.path)")
        HotkeyLogger.log("AXIsProcessTrusted(no prompt)=\(AXIsProcessTrusted())")

        detector.onBothCommandsPressed = { [weak self] in
            HotkeyLogger.log("Detector fired onBothCommandsPressed")
            DispatchQueue.main.async {
                self?.toggleOverlay()
            }
        }

        requestAccessibilityIfNeeded()
        installNSEventMonitors()
        tryInstallEventTap()
        startTrustPollingIfNeeded()

        lastStatusMessage = summaryStatus()
        HotkeyLogger.log("Monitor.start() done. \(lastStatusMessage)")
    }

    func stop() {
        HotkeyLogger.log("Monitor.stop()")
        trustPollTimer?.invalidate()
        trustPollTimer = nil
        removeNSEventMonitors()
        detector.uninstallEventTap()
        isEventTapInstalled = false
    }

    func toggleOverlay() {
        HotkeyLogger.log("toggleOverlay() current=\(isOverlayVisible) → \(!isOverlayVisible)")
        setOverlayVisible(!isOverlayVisible)
    }

    func setOverlayVisible(_ visible: Bool) {
        guard isOverlayVisible != visible else {
            HotkeyLogger.log("setOverlayVisible(\(visible)) ignored (already that value)")
            return
        }
        isOverlayVisible = visible
        HotkeyLogger.log("setOverlayVisible(\(visible)) callback=\(onOverlayVisibilityChange != nil)")
        onOverlayVisibilityChange?(visible)
    }

    // MARK: - Accessibility

    private func requestAccessibilityIfNeeded() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        isAccessibilityTrusted = AXIsProcessTrustedWithOptions(options)
        HotkeyLogger.log("AX prompt requested. trusted=\(isAccessibilityTrusted)")
    }

    private func refreshTrustState() {
        let trusted = AXIsProcessTrusted()
        if trusted != isAccessibilityTrusted {
            HotkeyLogger.log("AX trust changed → \(trusted)")
        }
        isAccessibilityTrusted = trusted
    }

    private func tryInstallEventTap() {
        refreshTrustState()
        HotkeyLogger.log("tryInstallEventTap trusted=\(isAccessibilityTrusted)")
        guard isAccessibilityTrusted else {
            lastStatusMessage = "Waiting for Accessibility permission"
            return
        }
        let ok = detector.installEventTap()
        isEventTapInstalled = ok
        lastStatusMessage = summaryStatus()
        HotkeyLogger.log("Event tap install result=\(ok)")
    }

    private func startTrustPollingIfNeeded() {
        trustPollTimer?.invalidate()
        guard !isAccessibilityTrusted || !isEventTapInstalled else { return }

        HotkeyLogger.log("Starting AX trust poll timer")
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshTrustState()
                if self.isAccessibilityTrusted && !self.isEventTapInstalled {
                    self.tryInstallEventTap()
                }
                if self.isAccessibilityTrusted && self.isEventTapInstalled {
                    self.trustPollTimer?.invalidate()
                    self.trustPollTimer = nil
                    HotkeyLogger.log("AX poll complete; tap installed")
                }
                self.lastStatusMessage = self.summaryStatus()
            }
        }
    }

    private func summaryStatus() -> String {
        "AX=\(isAccessibilityTrusted) tap=\(isEventTapInstalled) localMon=\(localMonitor != nil) globalMon=\(globalMonitor != nil)"
    }

    // MARK: - NSEvent monitors

    private func installNSEventMonitors() {
        removeNSEventMonitors()

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.detector.handleNSEvent(event, source: "local")
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.detector.handleNSEvent(event, source: "global")
        }

        HotkeyLogger.log("NSEvent monitors installed local=\(localMonitor != nil) global=\(globalMonitor != nil)")
    }

    private func removeNSEventMonitors() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
    }
}

// MARK: - Detector

final class DualCommandDetector: @unchecked Sendable {
    var onBothCommandsPressed: (() -> Void)?

    /// When true, NSEvent monitors ignore events (CGEventTap is authoritative).
    /// Avoids double-handling the same physical keypress from two sources.
    private(set) var prefersEventTap = false

    private let lock = NSLock()
    private var leftCommandDown = false
    private var rightCommandDown = false
    private var bothWereDown = false
    private var loggedFirstFlags = false

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private static let leftCommandBit: UInt = 0x00000008
    private static let rightCommandBit: UInt = 0x00000010
    private static let leftCommandKeyCode: UInt16 = 55
    private static let rightCommandKeyCode: UInt16 = 54

    func handleNSEvent(_ event: NSEvent, source: String) {
        guard event.type == .flagsChanged else { return }
        if prefersEventTap {
            // Tap is live; skip duplicate NSEvent copies of the same HID event.
            return
        }
        process(
            keyCode: event.keyCode,
            flagsRaw: event.modifierFlags.rawValue,
            source: source
        )
    }

    @discardableResult
    func installEventTap() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if eventTap != nil {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            HotkeyLogger.log("Event tap already installed; re-enabled")
            return true
        }

        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else {
                return Unmanaged.passUnretained(event)
            }
            let detector = Unmanaged<DualCommandDetector>.fromOpaque(refcon).takeUnretainedValue()
            return detector.handleCGEvent(type: type, event: event)
        }

        // Prefer session tap; fall back to HID tap. Use defaultTap (still pass-through).
        let locations: [(CGEventTapLocation, String)] = [
            (.cgSessionEventTap, "session"),
            (.cghidEventTap, "hid"),
        ]

        var created: CFMachPort?
        var createdLocation = ""
        for (location, name) in locations {
            if let tap = CGEvent.tapCreate(
                tap: location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: refcon
            ) {
                created = tap
                createdLocation = name
                break
            }
            HotkeyLogger.log("CGEvent.tapCreate failed for \(name) tap. AX=\(AXIsProcessTrusted())")
        }

        guard let tap = created else {
            HotkeyLogger.log("CGEvent.tapCreate FAILED for all locations. AX=\(AXIsProcessTrusted())")
            return false
        }

        eventTap = tap
        prefersEventTap = true
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        HotkeyLogger.log("CGEvent.tapCreate SUCCESS location=\(createdLocation); on main run loop")
        return true
    }

    func uninstallEventTap() {
        lock.lock()
        defer { lock.unlock() }

        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            self.eventTap = nil
        }
        prefersEventTap = false
        leftCommandDown = false
        rightCommandDown = false
        bothWereDown = false
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            HotkeyLogger.log("Event tap disabled by type=\(type.rawValue); re-enabling")
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .flagsChanged else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flagsRaw = UInt(event.flags.rawValue)
        process(keyCode: keyCode, flagsRaw: flagsRaw, source: "cgevent")
        return Unmanaged.passUnretained(event)
    }

    /// Update left/right command state and fire on rising edge of "both down".
    ///
    /// Real Mac keyboards often do **not** set `NX_DEVICERCMDKEYMASK` (0x10) on
    /// right ⌘ — logs showed `keyCode=54` with `devR=false`. So we track by
    /// keyCode (55 = left, 54 = right) on `flagsChanged`, and use the aggregate
    /// `.command` flag only as a hard resync when both sides are released.
    private func process(keyCode: UInt16, flagsRaw: UInt, source: String) {
        lock.lock()

        let deviceLeft = (flagsRaw & Self.leftCommandBit) != 0
        let deviceRight = (flagsRaw & Self.rightCommandBit) != 0
        let commandDown = (flagsRaw & NSEvent.ModifierFlags.command.rawValue) != 0
        let lowBits = flagsRaw & 0xFFFF

        if !loggedFirstFlags {
            loggedFirstFlags = true
            HotkeyLogger.log(
                "First flagsChanged seen src=\(source) keyCode=\(keyCode) flags=0x\(String(flagsRaw, radix: 16)) low=0x\(String(lowBits, radix: 16))"
            )
        }

        if !commandDown {
            // Aggregate Command fully up ⇒ both sides up.
            leftCommandDown = false
            rightCommandDown = false
        } else if keyCode == Self.leftCommandKeyCode || keyCode == Self.rightCommandKeyCode {
            // This flagsChanged is for one Command key: that key's state flipped.
            if keyCode == Self.leftCommandKeyCode {
                leftCommandDown.toggle()
            } else {
                rightCommandDown.toggle()
            }
            // First press from idle: if toggle somehow left both false while
            // Command is down, force the key that just changed to down.
            if !leftCommandDown && !rightCommandDown {
                if keyCode == Self.leftCommandKeyCode {
                    leftCommandDown = true
                } else {
                    rightCommandDown = true
                }
            }
        }
        // Other modifiers while Command held: leave L/R tracking alone.

        let bothDown = leftCommandDown && rightCommandDown
        let shouldFire = bothDown && !bothWereDown
        bothWereDown = bothDown

        let left = leftCommandDown
        let right = rightCommandDown
        lock.unlock()

        let isCommandRelated =
            keyCode == Self.leftCommandKeyCode
            || keyCode == Self.rightCommandKeyCode
            || commandDown
            || deviceLeft
            || deviceRight
            || left
            || right

        if isCommandRelated {
            HotkeyLogger.log(
                "flags src=\(source) key=\(keyCode) flags=0x\(String(flagsRaw, radix: 16)) low=0x\(String(lowBits, radix: 16)) devL=\(deviceLeft) devR=\(deviceRight) cmd=\(commandDown) L=\(left) R=\(right) both=\(bothDown) fire=\(shouldFire)"
            )
        }

        if shouldFire {
            HotkeyLogger.log("BOTH COMMANDS DOWN — firing hotkey callback")
            onBothCommandsPressed?()
        }
    }
}
