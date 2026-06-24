import AppKit
import ApplicationServices
import Darwin

final class FourFingerWindowDragController {
    private let multitouchListener = MultitouchDeviceListener()
    private var authorizationRetryTimer: Timer?
    private var authorizationRetryCount = 0
    private var isEnabled = false
    private var candidate: GestureCandidate?
    private var drag: ActiveDrag?
    private var suppressedUntilFingerCountChange = false
    private var lastObservedTouchCount: Int?
    private var frameCount = 0

    private let movementThreshold: CGFloat = 0.006
    private let updateInterval: TimeInterval = 1.0 / 100.0
    private let movementScale: CGFloat = 1.0

    init() {
        multitouchListener.delegate = self
        SuperLog.info("FourFingerWindowDragController initialized")
    }

    func setEnabled(_ enabled: Bool) {
        SuperLog.info("FourFingerWindowDragController.setEnabled(\(enabled))")
        isEnabled = enabled

        if enabled {
            startIfAuthorized()
        } else {
            stop()
        }
    }

    private func startIfAuthorized() {
        let accessibilityTrusted = isAccessibilityTrusted(promptIfNeeded: true)
        SuperLog.info("four finger drag permission check; accessibilityTrusted=\(accessibilityTrusted)")

        guard accessibilityTrusted else {
            SuperLog.error("four finger drag cannot start until Accessibility permission is granted")
            scheduleAuthorizationRetry()
            return
        }

        authorizationRetryTimer?.invalidate()
        authorizationRetryTimer = nil
        authorizationRetryCount = 0

        if multitouchListener.start() {
            SuperLog.info("four finger drag multitouch listener started")
        } else {
            SuperLog.error("four finger drag multitouch listener did not start; check previous logs for private framework load errors")
        }
    }

    private func stop() {
        authorizationRetryTimer?.invalidate()
        authorizationRetryTimer = nil
        authorizationRetryCount = 0

        endDrag(reason: "feature disabled")
        resetGestureState(reason: "feature disabled")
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
            SuperLog.info("four finger drag authorization retry timer already scheduled")
            return
        }

        authorizationRetryCount = 0
        SuperLog.info("scheduling four finger drag authorization retry timer")

        authorizationRetryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }

            self.authorizationRetryCount += 1
            let accessibilityTrusted = self.isAccessibilityTrusted(promptIfNeeded: false)

            if self.authorizationRetryCount == 1 || self.authorizationRetryCount.isMultiple(of: 10) {
                SuperLog.info("four finger drag authorization retry; attempt=\(self.authorizationRetryCount); accessibilityTrusted=\(accessibilityTrusted)")
            }

            guard accessibilityTrusted else {
                return
            }

            timer.invalidate()
            self.authorizationRetryTimer = nil
            self.authorizationRetryCount = 0
            SuperLog.info("four finger drag Accessibility permission granted; starting listener")
            self.startIfAuthorized()
        }
    }

    private func handleFrame(_ frame: TrackpadTouchFrame) {
        guard isEnabled else {
            return
        }

        frameCount += 1
        let touches = frame.touches.filter(\.isContact)
        let touchCount = touches.count

        if touchCount != lastObservedTouchCount {
            SuperLog.info("four finger drag touch count changed; previous=\(lastObservedTouchCount.map(String.init) ?? "nil"); current=\(touchCount); frame=\(frame.frame); rawTouchCount=\(frame.touches.count); timestamp=\(frame.timestamp)")
            lastObservedTouchCount = touchCount
            suppressedUntilFingerCountChange = false
        }

        guard touchCount == 4 else {
            if drag != nil {
                endDrag(reason: "touch count changed to \(touchCount)")
            }
            if candidate != nil {
                resetGestureState(reason: "touch count changed to \(touchCount)")
            }
            return
        }

        guard !suppressedUntilFingerCountChange else {
            return
        }

        let centroid = Self.centroid(of: touches)
        let now = ProcessInfo.processInfo.systemUptime

        if drag != nil {
            updateDrag(to: centroid, at: now, frame: frame.frame)
            return
        }

        if candidate == nil {
            candidate = GestureCandidate(
                startCentroid: centroid,
                startTime: now,
                startFrame: frame.frame
            )
            SuperLog.info("four finger drag candidate started; frame=\(frame.frame); centroid=\(Self.describe(centroid)); touches=\(Self.describeTouches(touches))")
            return
        }

        guard let candidate else {
            return
        }

        let normalizedDelta = CGPoint(
            x: centroid.x - candidate.startCentroid.x,
            y: centroid.y - candidate.startCentroid.y
        )
        let distance = hypot(normalizedDelta.x, normalizedDelta.y)

        guard distance >= movementThreshold else {
            return
        }

        beginDrag(
            startCentroid: candidate.startCentroid,
            currentCentroid: centroid,
            normalizedDelta: normalizedDelta,
            at: now,
            frame: frame.frame
        )
    }

    private func beginDrag(
        startCentroid: CGPoint,
        currentCentroid: CGPoint,
        normalizedDelta: CGPoint,
        at time: TimeInterval,
        frame: Int
    ) {
        let mouseLocation = NSEvent.mouseLocation
        let axMouseLocation = Self.accessibilityPoint(fromCocoaPoint: mouseLocation)
        let screen = Self.screen(containing: mouseLocation)
        SuperLog.info("four finger drag threshold crossed; frame=\(frame); startCentroid=\(Self.describe(startCentroid)); currentCentroid=\(Self.describe(currentCentroid)); normalizedDelta=\(Self.describe(normalizedDelta)); mouseCocoa=\(Self.describe(mouseLocation)); mouseAX=\(Self.describe(axMouseLocation)); screenFrame=\(Self.describe(screen?.frame))")

        guard let target = findMovableWindow(at: axMouseLocation) else {
            SuperLog.error("four finger drag could not find a movable window under mouse; suppressing until touch count changes")
            suppressedUntilFingerCountChange = true
            resetGestureState(reason: "no movable window")
            return
        }

        drag = ActiveDrag(
            window: target.window,
            windowDescription: target.description,
            startWindowPosition: target.position,
            startCentroid: startCentroid,
            screenSize: screen?.frame.size ?? Self.defaultScreenSize,
            lastUpdateTime: 0,
            updateCount: 0,
            skippedUpdateCount: 0,
            failedUpdateCount: 0,
            startTime: time
        )
        SuperLog.info("four finger drag started; frame=\(frame); target=\(target.description); startWindowPosition=\(Self.describe(target.position)); screenSize=\(Self.describe(screen?.frame.size ?? Self.defaultScreenSize))")
        updateDrag(to: currentCentroid, at: time, frame: frame, force: true)
    }

    private func updateDrag(
        to centroid: CGPoint,
        at time: TimeInterval,
        frame: Int,
        force: Bool = false
    ) {
        guard var drag else {
            return
        }

        if !force && time - drag.lastUpdateTime < updateInterval {
            drag.skippedUpdateCount += 1
            self.drag = drag
            return
        }

        let normalizedDelta = CGPoint(
            x: centroid.x - drag.startCentroid.x,
            y: centroid.y - drag.startCentroid.y
        )
        let pixelDelta = CGPoint(
            x: normalizedDelta.x * drag.screenSize.width * movementScale,
            y: -normalizedDelta.y * drag.screenSize.height * movementScale
        )
        var newPosition = CGPoint(
            x: drag.startWindowPosition.x + pixelDelta.x,
            y: drag.startWindowPosition.y + pixelDelta.y
        )

        guard let axValue = AXValueCreate(.cgPoint, &newPosition) else {
            SuperLog.error("four finger drag could not create AXValue for new position=\(Self.describe(newPosition))")
            return
        }

        let status = AXUIElementSetAttributeValue(
            drag.window,
            kAXPositionAttribute as CFString,
            axValue
        )

        let updateDelta = drag.lastUpdateTime > 0 ? time - drag.lastUpdateTime : 0
        drag.lastUpdateTime = time
        drag.updateCount += 1
        if status != .success {
            drag.failedUpdateCount += 1
        }

        if drag.updateCount == 1 || drag.updateCount.isMultiple(of: 15) || status != .success {
            SuperLog.info("four finger drag update; frame=\(frame); target=\(drag.windowDescription); status=\(status.rawValue); updateCount=\(drag.updateCount); failedUpdateCount=\(drag.failedUpdateCount); skippedUpdateCount=\(drag.skippedUpdateCount); updateDelta=\(String(format: "%.4f", updateDelta)); centroid=\(Self.describe(centroid)); normalizedDelta=\(Self.describe(normalizedDelta)); pixelDelta=\(Self.describe(pixelDelta)); newPosition=\(Self.describe(newPosition))")
        }

        self.drag = drag
    }

    private func endDrag(reason: String) {
        guard let drag else {
            return
        }

        let duration = ProcessInfo.processInfo.systemUptime - drag.startTime
        let averageUpdateHz = duration > 0 ? Double(drag.updateCount) / duration : 0
        SuperLog.info("four finger drag ended; reason=\(reason); target=\(drag.windowDescription); duration=\(String(format: "%.3f", duration)); updates=\(drag.updateCount); averageUpdateHz=\(String(format: "%.1f", averageUpdateHz)); skippedUpdates=\(drag.skippedUpdateCount); failedUpdates=\(drag.failedUpdateCount)")
        self.drag = nil
    }

    private func resetGestureState(reason: String) {
        if let candidate {
            SuperLog.info("four finger drag candidate reset; reason=\(reason); startFrame=\(candidate.startFrame); startCentroid=\(Self.describe(candidate.startCentroid))")
        }
        candidate = nil
    }

    private func findMovableWindow(at point: CGPoint) -> WindowTarget? {
        let systemWide = AXUIElementCreateSystemWide()
        var elementValue: AXUIElement?
        let hitStatus = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(point.x),
            Float(point.y),
            &elementValue
        )

        guard hitStatus == .success, let element = elementValue else {
            SuperLog.error("four finger drag AX hit-test failed; status=\(hitStatus.rawValue); point=\(Self.describe(point))")
            return nil
        }

        let window = resolveWindow(from: element) ?? element
        var pid: pid_t = 0
        AXUIElementGetPid(window, &pid)

        if pid == ProcessInfo.processInfo.processIdentifier {
            SuperLog.error("four finger drag ignored Super's own window; pid=\(pid)")
            return nil
        }

        let role = stringAttribute(kAXRoleAttribute, from: window) ?? "unknown"
        let title = stringAttribute(kAXTitleAttribute, from: window) ?? "untitled"
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "unknown"

        var settable = DarwinBoolean(false)
        let settableStatus = AXUIElementIsAttributeSettable(
            window,
            kAXPositionAttribute as CFString,
            &settable
        )
        guard settableStatus == .success, settable.boolValue else {
            SuperLog.error("four finger drag target position is not settable; status=\(settableStatus.rawValue); settable=\(settable.boolValue); app=\(appName); pid=\(pid); role=\(role); title=\(title)")
            return nil
        }

        guard let position = pointAttribute(kAXPositionAttribute, from: window) else {
            SuperLog.error("four finger drag could not read target position; app=\(appName); pid=\(pid); role=\(role); title=\(title)")
            return nil
        }

        AXUIElementSetMessagingTimeout(window, 0.2)

        let description = "app=\(appName); pid=\(pid); role=\(role); title=\(title)"
        SuperLog.info("four finger drag found target window; \(description); position=\(Self.describe(position)); hitPoint=\(Self.describe(point))")

        return WindowTarget(
            window: window,
            position: position,
            description: description
        )
    }

    private func resolveWindow(from element: AXUIElement) -> AXUIElement? {
        if let role = stringAttribute(kAXRoleAttribute, from: element), role == kAXWindowRole {
            return element
        }

        if let window = axElementAttribute(kAXWindowAttribute, from: element) {
            return window
        }

        var current: AXUIElement? = element
        for _ in 0..<8 {
            guard let parent = current.flatMap({ axElementAttribute(kAXParentAttribute, from: $0) }) else {
                break
            }

            if let role = stringAttribute(kAXRoleAttribute, from: parent), role == kAXWindowRole {
                return parent
            }

            current = parent
        }

        return nil
    }

    private func axElementAttribute(_ attribute: String, from element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let value else {
            return nil
        }

        guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
            SuperLog.error("four finger drag Accessibility attribute was not an AXUIElement; attribute=\(attribute)")
            return nil
        }

        return (value as! AXUIElement)
    }

    private func stringAttribute(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let value else {
            return nil
        }

        guard CFGetTypeID(value) == CFStringGetTypeID() else {
            return nil
        }

        return value as? String
    }

    private func pointAttribute(_ attribute: String, from element: AXUIElement) -> CGPoint? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard status == .success, let value else {
            return nil
        }

        guard CFGetTypeID(value) == AXValueGetTypeID() else {
            SuperLog.error("four finger drag Accessibility attribute was not an AXValue; attribute=\(attribute)")
            return nil
        }

        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cgPoint else {
            return nil
        }

        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else {
            return nil
        }

        return point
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

    private static func screen(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { screen in
            screen.frame.contains(point)
        } ?? NSScreen.main
    }

    private static var defaultScreenSize: CGSize {
        NSScreen.main?.frame.size ?? CGSize(width: 1440, height: 900)
    }

    private static func accessibilityPoint(fromCocoaPoint point: CGPoint) -> CGPoint {
        if let eventLocation = CGEvent(source: nil)?.location {
            return eventLocation
        }

        let mainHeight = NSScreen.screens.first?.frame.height ?? defaultScreenSize.height
        return CGPoint(x: point.x, y: mainHeight - point.y)
    }

    private static func describe(_ point: CGPoint) -> String {
        String(format: "(%.3f, %.3f)", point.x, point.y)
    }

    private static func describe(_ size: CGSize) -> String {
        String(format: "(%.1f x %.1f)", size.width, size.height)
    }

    private static func describe(_ rect: CGRect?) -> String {
        guard let rect else {
            return "nil"
        }

        return String(
            format: "(x=%.1f, y=%.1f, w=%.1f, h=%.1f)",
            rect.origin.x,
            rect.origin.y,
            rect.size.width,
            rect.size.height
        )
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

extension FourFingerWindowDragController: MultitouchDeviceListenerDelegate {
    func multitouchDeviceListener(_ listener: MultitouchDeviceListener, didReceive frame: TrackpadTouchFrame) {
        handleFrame(frame)
    }
}

private struct GestureCandidate {
    let startCentroid: CGPoint
    let startTime: TimeInterval
    let startFrame: Int
}

private struct ActiveDrag {
    let window: AXUIElement
    let windowDescription: String
    let startWindowPosition: CGPoint
    let startCentroid: CGPoint
    let screenSize: CGSize
    var lastUpdateTime: TimeInterval
    var updateCount: Int
    var skippedUpdateCount: Int
    var failedUpdateCount: Int
    let startTime: TimeInterval
}

private struct WindowTarget {
    let window: AXUIElement
    let position: CGPoint
    let description: String
}

protocol MultitouchDeviceListenerDelegate: AnyObject {
    func multitouchDeviceListener(_ listener: MultitouchDeviceListener, didReceive frame: TrackpadTouchFrame)
}

struct TrackpadTouchFrame {
    let touches: [TrackpadTouch]
    let timestamp: Double
    let frame: Int
}

struct TrackpadTouch {
    let id: Int32
    let state: Int32
    let x: Float
    let y: Float
    let total: Float
    let pressure: Float

    var isContact: Bool {
        state == MTTouchState.makeTouch.rawValue || state == MTTouchState.touching.rawValue
    }
}

private enum MTTouchState: Int32 {
    case notTracking = 0
    case startInRange = 1
    case hoverInRange = 2
    case makeTouch = 3
    case touching = 4
    case breakTouch = 5
    case lingerInRange = 6
    case outOfRange = 7
}

final class MultitouchDeviceListener {
    weak var delegate: MultitouchDeviceListenerDelegate?

    private var api: MultitouchSupportAPI?
    private var device: MTDeviceRef?
    private var isRunning = false
    private var frameWatchdogTimer: Timer?
    private var frameReceiveCount = 0
    private var listenerStartTime: TimeInterval = 0
    private var noFrameRestartCount = 0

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
        frameWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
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

        guard elapsed >= 2.5 else {
            return
        }

        guard noFrameRestartCount < 3 else {
            SuperLog.error("MultitouchDeviceListener frame watchdog saw no frames after restart attempts; elapsed=\(String(format: "%.1f", elapsed)); restartCount=\(noFrameRestartCount)")
            return
        }

        noFrameRestartCount += 1
        SuperLog.error("MultitouchDeviceListener frame watchdog saw no frames; restarting listener; elapsed=\(String(format: "%.1f", elapsed)); restartCount=\(noFrameRestartCount)")
        stop()
        _ = start()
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
                self.noFrameRestartCount = 0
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
