import AppKit
import ApplicationServices
import Darwin

final class MiddleClickController {
    private let multitouchListener = MultitouchDeviceListener()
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
        multitouchListener.delegate = self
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

        if multitouchListener.start() {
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
        multitouchListener.stop()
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
    fileprivate func multitouchDeviceListener(_ listener: MultitouchDeviceListener, didReceive frame: TrackpadTouchFrame) {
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

private protocol MultitouchDeviceListenerDelegate: AnyObject {
    func multitouchDeviceListener(_ listener: MultitouchDeviceListener, didReceive frame: TrackpadTouchFrame)
}

private struct TrackpadTouchFrame {
    let touches: [TrackpadTouch]
    let timestamp: Double
    let frame: Int
}

private final class MultitouchDeviceListener {
    weak var delegate: MultitouchDeviceListenerDelegate?

    private var api: MultitouchSupportAPI?
    private var device: MTDeviceRef?
    private var isRunning = false
    private var frameWatchdogTimer: Timer?
    private var frameReceiveCount = 0
    private var listenerStartTime: TimeInterval = 0
    private var hasLoggedNoFrameIdleState = false

    func start() -> Bool {
        SuperLog.info("MultitouchDeviceListener.start requested")

        guard !isRunning else {
            SuperLog.info("MultitouchDeviceListener.start ignored because listener is already running")
            return true
        }

        do {
            let api = try MultitouchSupportAPI.load()
            guard api.deviceIsAvailable() else {
                SuperLog.error("MultitouchSupport reports no available multitouch device")
                return false
            }

            guard let device = api.createDefaultDevice() else {
                SuperLog.error("MTDeviceCreateDefault returned nil")
                return false
            }

            api.registerContactFrameCallback(device, multitouchFrameCallback)
            let status = api.startDevice(device, 0)
            guard status == 0 else {
                SuperLog.error("MTDeviceStart failed; status=\(status)")
                api.unregisterContactFrameCallback?(device, multitouchFrameCallback)
                api.releaseDevice(device)
                return false
            }

            self.api = api
            self.device = device
            isRunning = true
            frameReceiveCount = 0
            hasLoggedNoFrameIdleState = false
            listenerStartTime = ProcessInfo.processInfo.systemUptime
            MultitouchDeviceListener.activeListener = self
            scheduleFrameWatchdog()

            SuperLog.info("MultitouchDeviceListener started; device=\(String(describing: device))")
            return true
        } catch {
            SuperLog.error("MultitouchDeviceListener could not load private MultitouchSupport API", error: error)
            return false
        }
    }

    func stop() {
        SuperLog.info("MultitouchDeviceListener.stop requested")
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = nil

        guard isRunning, let api, let device else {
            SuperLog.info("MultitouchDeviceListener.stop ignored because listener is not running")
            return
        }

        api.unregisterContactFrameCallback?(device, multitouchFrameCallback)
        let status = api.stopDevice(device)
        if status != 0 {
            SuperLog.error("MTDeviceStop returned non-zero status=\(status)")
        }
        api.releaseDevice(device)

        isRunning = false
        self.api = nil
        self.device = nil
        if MultitouchDeviceListener.activeListener === self {
            MultitouchDeviceListener.activeListener = nil
        }

        SuperLog.info("MultitouchDeviceListener stopped")
    }

    private func scheduleFrameWatchdog() {
        frameWatchdogTimer?.invalidate()
        frameWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.checkFrameWatchdog()
        }
        SuperLog.info("MultitouchDeviceListener frame watchdog scheduled")
    }

    private func checkFrameWatchdog() {
        guard isRunning else {
            return
        }

        let elapsed = ProcessInfo.processInfo.systemUptime - listenerStartTime
        guard frameReceiveCount == 0 else {
            if Int(elapsed).isMultiple(of: 15) {
                SuperLog.info("MultitouchDeviceListener frame watchdog ok; elapsed=\(String(format: "%.1f", elapsed)); frameReceiveCount=\(frameReceiveCount)")
            }
            return
        }

        guard !hasLoggedNoFrameIdleState else {
            return
        }

        hasLoggedNoFrameIdleState = true
        SuperLog.info("MultitouchDeviceListener frame watchdog has not seen frames yet; elapsed=\(String(format: "%.1f", elapsed)); this is expected while the trackpad is idle")
    }

    fileprivate func receive(
        touchesRawPointer: UnsafeMutableRawPointer,
        touchCount: Int32,
        timestamp: Double,
        frame: Int32
    ) {
        guard touchCount >= 0 else {
            return
        }

        let touches = touchesRawPointer.assumingMemoryBound(to: MTTouch.self)
        let copiedTouches = (0..<Int(touchCount)).map { index -> TrackpadTouch in
            let touch = touches[index]
            return TrackpadTouch(
                id: touch.identifier,
                state: touch.state,
                x: touch.normalizedPosition.position.x,
                y: touch.normalizedPosition.position.y,
                total: touch.total,
                pressure: touch.pressure
            )
        }
        let copiedFrame = TrackpadTouchFrame(
            touches: copiedTouches,
            timestamp: timestamp,
            frame: Int(frame)
        )

        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }

            self.frameReceiveCount += 1
            if self.frameReceiveCount == 1 {
                SuperLog.info("MultitouchDeviceListener first frame received; touchCount=\(copiedFrame.touches.count); frame=\(copiedFrame.frame); timestamp=\(copiedFrame.timestamp)")
            }

            self.delegate?.multitouchDeviceListener(self, didReceive: copiedFrame)
        }
    }

    fileprivate nonisolated(unsafe) static weak var activeListener: MultitouchDeviceListener?
}

private let multitouchFrameCallback: MTFrameCallbackFunction = { _, touches, touchCount, timestamp, frame in
    MultitouchDeviceListener.activeListener?.receive(
        touchesRawPointer: touches,
        touchCount: touchCount,
        timestamp: timestamp,
        frame: frame
    )
}

private struct MultitouchSupportAPI {
    let handle: UnsafeMutableRawPointer
    let deviceIsAvailable: MTDeviceIsAvailableFunction
    let createDefaultDevice: MTDeviceCreateDefaultFunction
    let startDevice: MTDeviceStartFunction
    let stopDevice: MTDeviceStopFunction
    let releaseDevice: MTDeviceReleaseFunction
    let registerContactFrameCallback: MTRegisterContactFrameCallbackFunction
    let unregisterContactFrameCallback: MTUnregisterContactFrameCallbackFunction?

    static func load() throws -> MultitouchSupportAPI {
        if let loadedAPI {
            return loadedAPI
        }

        let frameworkPath = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(frameworkPath, RTLD_NOW) else {
            throw MultitouchSupportError.loadFailed(String(cString: dlerror()))
        }

        do {
            let api = try MultitouchSupportAPI(
                handle: handle,
                deviceIsAvailable: symbol("MTDeviceIsAvailable", from: handle),
                createDefaultDevice: symbol("MTDeviceCreateDefault", from: handle),
                startDevice: symbol("MTDeviceStart", from: handle),
                stopDevice: symbol("MTDeviceStop", from: handle),
                releaseDevice: symbol("MTDeviceRelease", from: handle),
                registerContactFrameCallback: symbol("MTRegisterContactFrameCallback", from: handle),
                unregisterContactFrameCallback: optionalSymbol("MTUnregisterContactFrameCallback", from: handle)
            )
            loadedAPI = api
            SuperLog.info("MultitouchSupport private framework loaded from \(frameworkPath)")
            return api
        } catch {
            dlclose(handle)
            throw error
        }
    }

    private static nonisolated(unsafe) var loadedAPI: MultitouchSupportAPI?

    private static func symbol<T>(_ name: String, from handle: UnsafeMutableRawPointer) throws -> T {
        guard let pointer = dlsym(handle, name) else {
            throw MultitouchSupportError.missingSymbol(name)
        }

        return unsafeBitCast(pointer, to: T.self)
    }

    private static func optionalSymbol<T>(_ name: String, from handle: UnsafeMutableRawPointer) -> T? {
        guard let pointer = dlsym(handle, name) else {
            SuperLog.info("optional MultitouchSupport symbol unavailable; symbol=\(name)")
            return nil
        }

        return unsafeBitCast(pointer, to: T.self)
    }
}

private enum MultitouchSupportError: LocalizedError {
    case loadFailed(String)
    case missingSymbol(String)

    var errorDescription: String? {
        switch self {
        case .loadFailed(let message):
            return "dlopen failed: \(message)"
        case .missingSymbol(let symbol):
            return "missing symbol: \(symbol)"
        }
    }
}

private typealias MTDeviceRef = UnsafeMutableRawPointer
private typealias MTFrameCallbackFunction = @convention(c) (
    MTDeviceRef,
    UnsafeMutableRawPointer,
    Int32,
    Double,
    Int32
) -> Void
private typealias MTDeviceIsAvailableFunction = @convention(c) () -> Bool
private typealias MTDeviceCreateDefaultFunction = @convention(c) () -> MTDeviceRef?
private typealias MTDeviceStartFunction = @convention(c) (MTDeviceRef?, Int32) -> Int32
private typealias MTDeviceStopFunction = @convention(c) (MTDeviceRef?) -> Int32
private typealias MTDeviceReleaseFunction = @convention(c) (MTDeviceRef?) -> Void
private typealias MTRegisterContactFrameCallbackFunction = @convention(c) (MTDeviceRef?, MTFrameCallbackFunction?) -> Void
private typealias MTUnregisterContactFrameCallbackFunction = @convention(c) (MTDeviceRef?, MTFrameCallbackFunction?) -> Void

private struct MTPoint {
    var x: Float
    var y: Float
}

private struct MTVector {
    var position: MTPoint
    var velocity: MTPoint
}

private struct MTTouch {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var fingerId: Int32
    var handId: Int32
    var normalizedPosition: MTVector
    var total: Float
    var pressure: Float
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var absolutePosition: MTVector
    var field14: Int32
    var field15: Int32
    var density: Float
}
