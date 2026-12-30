import CoreGraphics
import Foundation

/// Decides which clicks came from a corner tap rather than from the person.
///
/// With Tap to click on, macOS turns every tap into a click just after the
/// finger lifts. One lift accounts for one click at most, and only briefly.
nonisolated struct CornerTapClicks {
    /// Generous: an unused allowance expires, and clicks from anything but the
    /// trackpad never reach this.
    static let allowance: TimeInterval = 0.4

    private var lifts: [TimeInterval] = []
    private var isSwallowingRelease = false

    mutating func cornerTapLifted(at time: TimeInterval) {
        lifts.append(time)
    }

    /// From here on a click may belong to that touch instead.
    mutating func otherTouchLanded() {
        lifts = []
    }

    /// `isOtherFingerDown`: another finger is on the trackpad, so this may be its click.
    mutating func swallowsPress(at time: TimeInterval, isOtherFingerDown: Bool) -> Bool {
        // Whatever became of an earlier press, this is a new one.
        isSwallowingRelease = false
        lifts.removeAll { time - $0 > Self.allowance }
        guard !isOtherFingerDown, !lifts.isEmpty else { return false }
        lifts.removeFirst()
        isSwallowingRelease = true
        return true
    }

    mutating func swallowsRelease() -> Bool {
        defer { isSwallowingRelease = false }
        return isSwallowingRelease
    }

    mutating func reset() {
        lifts = []
        isSwallowingRelease = false
    }
}

/// Keeps corner taps from also clicking whatever is under the pointer.
///
/// The event tap is switched on when a finger lands in a corner and off again
/// moments later, so ordinary clicks never pass through Super. It has its own
/// thread, because a busy main thread would otherwise hold clicks up.
nonisolated final class TrackpadCornerClickFilter: @unchecked Sendable {
    private static let idleDelay: TimeInterval = 1

    /// Whether a finger that isn't tapping a corner is on the trackpad.
    private let isOtherFingerDown: @Sendable () -> Bool
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "bartoszbak.org.Super.trackpad-corner-clicks")
    private var clicks = CornerTapClicks()
    private var eventTap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var isOn = false
    private var useCount = 0
    private var lastLift: TimeInterval?

    init(isOtherFingerDown: @escaping @Sendable () -> Bool) {
        self.isOtherFingerDown = isOtherFingerDown
    }

    /// Needs Accessibility. Returns false if macOS refused the event tap.
    func start() -> Bool {
        lock.lock()
        let isRunning = eventTap != nil
        lock.unlock()
        guard !isRunning else { return true }

        let mask = CGEventMask(1) << CGEventType.leftMouseDown.rawValue
            | CGEventMask(1) << CGEventType.leftMouseUp.rawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let filter = Unmanaged<TrackpadCornerClickFilter>.fromOpaque(context).takeUnretainedValue()
                return filter.swallows(type, event) ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            return false
        }
        CGEvent.tapEnable(tap: tap, enable: false)

        let ready = DispatchSemaphore(value: 0)
        // The thread keeps the filter alive until `stop` ends its run loop.
        nonisolated(unsafe) let tapSource = source
        let thread = Thread {
            let runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(runLoop, tapSource, .commonModes)
            self.lock.lock()
            self.runLoop = runLoop
            self.lock.unlock()
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "Trackpad corner clicks"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()

        lock.lock()
        eventTap = tap
        lock.unlock()
        return true
    }

    func stop() {
        lock.lock()
        let tap = eventTap
        let runLoop = runLoop
        eventTap = nil
        self.runLoop = nil
        isOn = false
        clicks.reset()
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoop {
            CFRunLoopStop(runLoop)
        }
    }

    func cornerTouchLanded() {
        // Without Tap to click a click is always a real press.
        guard Self.isTapToClickOn else { return }
        lock.lock()
        useCount += 1
        let use = useCount
        let tap = isOn ? nil : eventTap
        if tap != nil {
            isOn = true
            clicks.reset()
        }
        lock.unlock()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        queue.asyncAfter(deadline: .now() + Self.idleDelay) { [weak self] in
            self?.turnOff(ifUnusedSince: use)
        }
    }

    func cornerTapLifted() {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        lastLift = now
        guard isOn else { return }
        clicks.cornerTapLifted(at: now)
    }

    func otherTouchLanded() {
        lock.lock()
        defer { lock.unlock() }
        guard isOn else { return }
        clicks.otherTouchLanded()
    }

    private func turnOff(ifUnusedSince use: Int) {
        lock.lock()
        guard isOn, useCount == use else {
            lock.unlock()
            return
        }
        isOn = false
        let tap = eventTap
        lock.unlock()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
    }

    private func swallows(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            lock.lock()
            clicks.reset()
            let tap = isOn ? eventTap : nil
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        case .leftMouseDown:
            // Other apps' synthetic clicks and other mice are never ours.
            let subtype = event.getIntegerValueField(.mouseEventSubtype)
            let isFromTrackpad = event.getIntegerValueField(.eventSourceUnixProcessID) == 0
                && subtype == Self.trackpadSubtype
            let otherFingerDown = isOtherFingerDown()
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            let swallows = isFromTrackpad && clicks.swallowsPress(at: now, isOtherFingerDown: otherFingerDown)
            let sinceLift = lastLift.map { Int((now - $0) * 1000) } ?? -1
            lock.unlock()
            // Only clicks within a second of a corner touch get here.
            DispatchQueue.main.async {
                SuperLog.info(
                    "click after a trackpad corner touch; swallowed=\(swallows); millisecondsSinceTap=\(sinceLift); otherFingerDown=\(otherFingerDown); subtype=\(subtype)"
                )
            }
            return swallows
        case .leftMouseUp:
            lock.lock()
            defer { lock.unlock() }
            return clicks.swallowsRelease()
        default:
            return false
        }
    }

    /// `NSEvent.EventSubtype.touch`: the event came from a touch device.
    private static let trackpadSubtype: Int64 = 3

    /// System Settings → Trackpad → Tap to click, for the built-in trackpad.
    private static var isTapToClickOn: Bool {
        CFPreferencesGetAppBooleanValue(
            "Clicking" as CFString,
            "com.apple.AppleMultitouchTrackpad" as CFString,
            nil
        )
    }
}
