import AppKit
import ApplicationServices
import Darwin

final class MiddleClickController {
    /// App Wheel owns three-finger touches while its trackpad gesture is enabled.
    var shouldSuppressTap: () -> Bool = { false }
    private var authorizationRetryTimer: Timer?
    private var authorizationRetryCount = 0
    private var isEnabled = false
    private var activeTap: ThreeFingerTapCandidate?
    private var sequenceStartTime: TimeInterval?
    private var suppressedUntilAllTouchesEnd = false
    private var contactFilter = MiddleClickContactFilter()
    private let postClick: () -> Void

    private let targetFingerCount = 3
    private let maxFingerGatherDuration: TimeInterval = 0.20
    private let maxTapDuration: TimeInterval = 0.35
    private let maxCentroidTravel: CGFloat = 0.05
    private let maxFingerTravel: CGFloat = 0.08

    init(postClick: (() -> Void)? = nil) {
        self.postClick = postClick ?? MiddleMouseClickSynthesizer.postClick
        SuperLog.info("MiddleClickController initialized")
    }

    func setEnabled(_ enabled: Bool) {
        SuperLog.info("MiddleClickController.setEnabled(\(enabled))")
        isEnabled = enabled

        if enabled {
            startIfAuthorized()
        } else {
            stop()
        }
    }

    private func startIfAuthorized() {
        let accessibilityTrusted = isAccessibilityTrusted(promptIfNeeded: true)
        SuperLog.info("middle click permission check; accessibilityTrusted=\(accessibilityTrusted)")

        guard accessibilityTrusted else {
            SuperLog.error("middle click cannot start until Accessibility permission is granted")
            scheduleAuthorizationRetry()
            return
        }

        authorizationRetryTimer?.invalidate()
        authorizationRetryTimer = nil
        authorizationRetryCount = 0

        if MultitouchDeviceListener.shared.addObserver(self) {
            SuperLog.info("middle click multitouch listener started")
        } else {
            SuperLog.error("middle click multitouch listener did not start; check previous logs for private framework load errors")
        }
    }

    private func stop() {
        authorizationRetryTimer?.invalidate()
        authorizationRetryTimer = nil
        authorizationRetryCount = 0

        resetTouchState(reason: "feature disabled")
        contactFilter.reset()
        MultitouchDeviceListener.shared.removeObserver(self)
    }

    private func isAccessibilityTrusted(promptIfNeeded: Bool) -> Bool {
        if promptIfNeeded {
            let promptOption = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            let options = [promptOption: true] as CFDictionary

            return AXIsProcessTrustedWithOptions(options)
        }

        return AXIsProcessTrusted()
    }

    private func scheduleAuthorizationRetry() {
        guard authorizationRetryTimer == nil else {
            SuperLog.info("middle click authorization retry timer already scheduled")
            return
        }

        authorizationRetryCount = 0
        SuperLog.info("scheduling middle click authorization retry timer")

        authorizationRetryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }

            self.authorizationRetryCount += 1
            let accessibilityTrusted = self.isAccessibilityTrusted(promptIfNeeded: false)

            if self.authorizationRetryCount == 1 || self.authorizationRetryCount.isMultiple(of: 10) {
                SuperLog.info("middle click authorization retry; attempt=\(self.authorizationRetryCount); accessibilityTrusted=\(accessibilityTrusted)")
            }

            guard accessibilityTrusted else {
                return
            }

            timer.invalidate()
            self.authorizationRetryTimer = nil
            self.authorizationRetryCount = 0
            SuperLog.info("middle click Accessibility permission granted; starting listener")
            self.startIfAuthorized()
        }
    }

    /// Processes a copied contact frame; listening, permissions and event posting
    /// stay separate so gesture regressions can be tested without real input.
    func processTouches(_ touches: [TrackpadTouch], at now: TimeInterval, frame: Int) {
        let previousIgnoredIDs = contactFilter.ignoredTouchIDs
        let contacts = contactFilter.contacts(in: touches)
        if previousIgnoredIDs != contactFilter.ignoredTouchIDs {
            SuperLog.info(
                "middle click edge contact filter updated; ignoredIDs=\(contactFilter.ignoredTouchIDs.sorted()); frame=\(frame)"
            )
        }
        let contactCount = contacts.count

        if shouldSuppressTap() {
            cancelTap(reason: "App Wheel owns the gesture", suppressUntilAllTouchesEnd: true)
        }

        if contactCount == 0 {
            if let activeTap {
                finishTap(activeTap, at: now, frame: frame)
            }

            resetTouchState(reason: "all touches ended", logCandidate: false)
            return
        }

        if sequenceStartTime == nil {
            sequenceStartTime = now
        }

        guard !suppressedUntilAllTouchesEnd else {
            return
        }

        // Also reject gestures that start with four fingers, rather than
        // accidentally starting a three-finger tap as one of them lifts.
        guard contactCount <= targetFingerCount else {
            cancelTap(reason: "contact count changed to \(contactCount)", suppressUntilAllTouchesEnd: true)
            return
        }

        if activeTap != nil {
            continueTap(with: contacts, contactCount: contactCount, at: now, frame: frame)
            return
        }

        guard contactCount == targetFingerCount else {
            return
        }

        let sequenceElapsed = now - (sequenceStartTime ?? now)
        guard sequenceElapsed <= maxFingerGatherDuration else {
            return
        }

        startTap(with: contacts, at: now, frame: frame)
    }

    private func startTap(with touches: [TrackpadTouch], at time: TimeInterval, frame: Int) {
        let positions = Dictionary(uniqueKeysWithValues: touches.map { touch in
            (touch.id, CGPoint(x: CGFloat(touch.x), y: CGFloat(touch.y)))
        })
        let centroid = Self.centroid(of: touches)
        let candidate = ThreeFingerTapCandidate(
            startTime: sequenceStartTime ?? time,
            startFrame: frame,
            startCentroid: centroid,
            startPositions: positions,
            maxCentroidTravel: 0,
            maxFingerTravel: 0,
            isEnding: false
        )

        activeTap = candidate
        SuperLog.info("middle click candidate started; frame=\(frame); centroid=\(Self.describe(centroid)); touches=\(Self.describeTouches(touches))")
    }

    private func continueTap(
        with touches: [TrackpadTouch],
        contactCount: Int,
        at time: TimeInterval,
        frame: Int
    ) {
        guard var candidate = activeTap else {
            return
        }

        if contactCount < targetFingerCount {
            candidate.isEnding = true
            activeTap = candidate

            if time - candidate.startTime > maxTapDuration {
                cancelTap(reason: "tap duration exceeded while ending", suppressUntilAllTouchesEnd: true)
            }
            return
        }

        guard contactCount == targetFingerCount else {
            cancelTap(reason: "contact count changed to \(contactCount)", suppressUntilAllTouchesEnd: true)
            return
        }

        guard !candidate.isEnding else {
            cancelTap(reason: "contacts resumed after release began", suppressUntilAllTouchesEnd: true)
            return
        }

        let duration = time - candidate.startTime
        guard duration <= maxTapDuration else {
            cancelTap(reason: "tap duration exceeded", suppressUntilAllTouchesEnd: true)
            return
        }

        let centroid = Self.centroid(of: touches)
        let centroidTravel = Self.distance(from: candidate.startCentroid, to: centroid)
        var maxFingerDistance = candidate.maxFingerTravel

        for touch in touches {
            guard let startPosition = candidate.startPositions[touch.id] else {
                cancelTap(reason: "touch identity changed", suppressUntilAllTouchesEnd: true)
                return
            }

            let position = CGPoint(x: CGFloat(touch.x), y: CGFloat(touch.y))
            maxFingerDistance = max(maxFingerDistance, Self.distance(from: startPosition, to: position))
        }

        candidate.maxCentroidTravel = max(candidate.maxCentroidTravel, centroidTravel)
        candidate.maxFingerTravel = maxFingerDistance

        guard candidate.maxCentroidTravel <= maxCentroidTravel else {
            cancelTap(reason: "centroid moved \(Self.describe(candidate.maxCentroidTravel))", suppressUntilAllTouchesEnd: true)
            return
        }

        guard candidate.maxFingerTravel <= maxFingerTravel else {
            cancelTap(reason: "finger moved \(Self.describe(candidate.maxFingerTravel))", suppressUntilAllTouchesEnd: true)
            return
        }

        activeTap = candidate
    }

    private func finishTap(_ candidate: ThreeFingerTapCandidate, at time: TimeInterval, frame: Int) {
        let duration = time - candidate.startTime

        guard duration <= maxTapDuration else {
            SuperLog.info("middle click candidate ignored; reason=tap duration exceeded; duration=\(String(format: "%.3f", duration)); frame=\(frame)")
            return
        }

        guard candidate.maxCentroidTravel <= maxCentroidTravel,
              candidate.maxFingerTravel <= maxFingerTravel else {
            SuperLog.info("middle click candidate ignored; reason=movement threshold exceeded; duration=\(String(format: "%.3f", duration)); maxCentroidTravel=\(Self.describe(candidate.maxCentroidTravel)); maxFingerTravel=\(Self.describe(candidate.maxFingerTravel)); frame=\(frame)")
            return
        }

        SuperLog.info("middle click three-finger tap recognized; duration=\(String(format: "%.3f", duration)); startFrame=\(candidate.startFrame); endFrame=\(frame); maxCentroidTravel=\(Self.describe(candidate.maxCentroidTravel)); maxFingerTravel=\(Self.describe(candidate.maxFingerTravel))")
        postClick()
    }

    private func cancelTap(reason: String, suppressUntilAllTouchesEnd: Bool) {
        if let activeTap {
            let duration = ProcessInfo.processInfo.systemUptime - activeTap.startTime
            SuperLog.info("middle click candidate cancelled; reason=\(reason); duration=\(String(format: "%.3f", duration)); startFrame=\(activeTap.startFrame); maxCentroidTravel=\(Self.describe(activeTap.maxCentroidTravel)); maxFingerTravel=\(Self.describe(activeTap.maxFingerTravel))")
        }

        activeTap = nil
        suppressedUntilAllTouchesEnd = suppressUntilAllTouchesEnd
    }

    private func resetTouchState(reason: String, logCandidate: Bool = true) {
        if logCandidate, let activeTap {
            SuperLog.info("middle click candidate reset; reason=\(reason); startFrame=\(activeTap.startFrame)")
        }

        activeTap = nil
        sequenceStartTime = nil
        suppressedUntilAllTouchesEnd = false
    }

    private static func centroid(of touches: [TrackpadTouch]) -> CGPoint {
        let sum = touches.reduce(CGPoint.zero) { partial, touch in
            CGPoint(
                x: partial.x + CGFloat(touch.x),
                y: partial.y + CGFloat(touch.y)
            )
        }

        return CGPoint(
            x: sum.x / CGFloat(touches.count),
            y: sum.y / CGFloat(touches.count)
        )
    }

    private static func distance(from first: CGPoint, to second: CGPoint) -> CGFloat {
        hypot(second.x - first.x, second.y - first.y)
    }

    private static func describe(_ point: CGPoint) -> String {
        String(format: "(%.3f, %.3f)", point.x, point.y)
    }

    private static func describe(_ value: CGFloat) -> String {
        String(format: "%.4f", Double(value))
    }

    private static func describeTouches(_ touches: [TrackpadTouch]) -> String {
        touches
            .map { touch in
                String(
                    format: "id=%d state=%d pos=(%.3f,%.3f) total=%.3f pressure=%.3f",
                    touch.id,
                    touch.state,
                    touch.x,
                    touch.y,
                    touch.total,
                    touch.pressure
                )
            }
            .joined(separator: " | ")
    }
}

extension MiddleClickController: MultitouchDeviceListenerDelegate {
    func multitouchDeviceListener(_ listener: MultitouchDeviceListener, didReceive frame: TrackpadTouchFrame) {
        guard isEnabled else { return }
        processTouches(frame.touches, at: ProcessInfo.processInfo.systemUptime, frame: frame.frame)
    }
}

private struct ThreeFingerTapCandidate {
    let startTime: TimeInterval
    let startFrame: Int
    let startCentroid: CGPoint
    let startPositions: [Int32: CGPoint]
    var maxCentroidTravel: CGFloat
    var maxFingerTravel: CGFloat
    var isEnding: Bool
}

private enum MiddleMouseClickSynthesizer {
    private static var nextEventNumber: Int64 = 1

    static func postClick() {
        let location = CGEvent(source: nil)?.location ?? fallbackQuartzMouseLocation()
        let eventNumber = nextEventNumber
        nextEventNumber += 1

        SuperLog.info("posting middle mouse click; eventNumber=\(eventNumber); location=\(describe(location))")
        post(type: .otherMouseDown, at: location, eventNumber: eventNumber, pressure: 1)
        post(type: .otherMouseUp, at: location, eventNumber: eventNumber, pressure: 0)
    }

    private static func post(
        type: CGEventType,
        at location: CGPoint,
        eventNumber: Int64,
        pressure: Double
    ) {
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: location,
            mouseButton: .center
        ) else {
            SuperLog.error("could not create middle mouse event; type=\(type.rawValue); location=\(describe(location))")
            return
        }

        event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(CGMouseButton.center.rawValue))
        event.setDoubleValueField(.mouseEventPressure, value: pressure)
        event.post(tap: .cghidEventTap)
    }

    private static func fallbackQuartzMouseLocation() -> CGPoint {
        let cocoaLocation = NSEvent.mouseLocation
        let mainScreenHeight = NSScreen.screens.first?.frame.height ?? 0

        return CGPoint(x: cocoaLocation.x, y: mainScreenHeight - cocoaLocation.y)
    }

    private static func describe(_ point: CGPoint) -> String {
        String(format: "(%.1f, %.1f)", point.x, point.y)
    }
}
