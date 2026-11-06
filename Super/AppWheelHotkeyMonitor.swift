@preconcurrency import CoreFoundation
import CoreGraphics
import Foundation

/// Watches for the App Wheel shortcut being held and released.
///
/// An active event tap is needed here: Carbon hotkeys can't tell left and right modifiers apart,
/// and an event monitor couldn't stop the keystroke from also reaching the frontmost app. The tap
/// runs on its own thread, because every keystroke on the Mac waits for it to answer, and that
/// mustn't depend on how busy Super's main thread is.
nonisolated final class AppWheelHotkeyMonitor: @unchecked Sendable {
    /// Both are called on the main thread.
    var onPress: (@MainActor () -> Void)?
    var onRelease: (@MainActor () -> Void)?

    private let lock = NSLock()
    private var recognizer = AppWheelChordRecognizer(shortcut: nil)
    private var tap: CFMachPort?

    func setShortcut(_ shortcut: AppWheelShortcut?) {
        lock.withLock { recognizer.shortcut = shortcut }
    }

    /// While a shortcut is being recorded, its keys need to reach the recorder.
    func setSuspended(_ suspended: Bool) {
        let outcome = lock.withLock {
            recognizer.isSuspended = suspended
            return suspended ? recognizer.cancel() : AppWheelChordRecognizer.Outcome()
        }
        deliver(outcome)
    }

    /// Returns false if the tap couldn't be created, which means Accessibility isn't granted.
    func start() -> Bool {
        guard tap == nil else { return true }

        let events: [CGEventType] = [.flagsChanged, .keyDown, .keyUp]
        let mask = events.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<AppWheelHotkeyMonitor>.fromOpaque(context).takeUnretainedValue()
            return monitor.handle(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }

        self.tap = tap
        lock.withLock { _ = recognizer.resynchronize(heldModifiers: Self.physicallyHeldModifiers(), keyIsDown: Self.keyIsDown) }

        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            // Returns once the tap is invalidated, because that leaves the run loop with no source.
            CFRunLoopRun()
        }
        thread.name = "App Wheel hotkey"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        self.tap = nil
        deliver(lock.withLock { recognizer.cancel() })
    }

    /// Returns true when the event should be swallowed.
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = DictateShortcutPolicy.modifierFlags(from: event.flags)

        let outcome: AppWheelChordRecognizer.Outcome = lock.withLock {
            switch type {
            case .tapDisabledByTimeout, .tapDisabledByUserInput:
                if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
                return recognizer.resynchronize(heldModifiers: Self.physicallyHeldModifiers(), keyIsDown: Self.keyIsDown)
            case .flagsChanged:
                return recognizer.flagsChanged(keyCode: keyCode, flags: flags)
            case .keyDown:
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                return recognizer.keyDown(keyCode: keyCode, isRepeat: isRepeat, flags: flags)
            case .keyUp:
                return recognizer.keyUp(keyCode: keyCode)
            default:
                return AppWheelChordRecognizer.Outcome()
            }
        }
        deliver(outcome)
        return outcome.swallow
    }

    private func deliver(_ outcome: AppWheelChordRecognizer.Outcome) {
        guard let transition = outcome.transition else { return }
        DispatchQueue.main.async { [self] in
            switch transition {
            case .pressed: onPress?()
            case .released: onRelease?()
            }
        }
    }

    private static func keyIsDown(_ keyCode: UInt16) -> Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(keyCode))
    }

    private static func physicallyHeldModifiers() -> Set<DictatePhysicalModifier> {
        Set(DictatePhysicalModifier.allCases.filter { keyIsDown($0.keyCode) })
    }
}
