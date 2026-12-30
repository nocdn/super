import AppKit
import Darwin
import os

protocol MultitouchDeviceListenerDelegate: AnyObject {
    func multitouchDeviceListener(_ listener: MultitouchDeviceListener, didReceive frame: TrackpadTouchFrame)
}

/// Gets every frame straight away on the trackpad's own thread, for work that can't wait for the
/// main thread. Implementations must be quick.
nonisolated protocol TrackpadFrameReceiver: AnyObject, Sendable {
    func receive(_ frame: TrackpadTouchFrame)
    /// Any touches in progress are gone.
    func trackpadDidRestart()
}

nonisolated struct TrackpadTouchFrame {
    let touches: [TrackpadTouch]
    let timestamp: Double
    let frame: Int
}

/// The built-in trackpad's raw touches, shared by every feature that wants them. The device only
/// runs while something is observing it.
final class MultitouchDeviceListener {
    static let shared = MultitouchDeviceListener()

    private struct WeakObserver {
        weak var value: MultitouchDeviceListenerDelegate?
    }

    private var observers: [WeakObserver] = []
    private nonisolated let frameReceivers = OSAllocatedUnfairLock<[TrackpadFrameReceiver]>(initialState: [])
    private var wakeObserver: NSObjectProtocol?
    private var api: MultitouchSupportAPI?
    private var device: MTDeviceRef?
    private var isRunning = false
    private var frameWatchdogTimer: Timer?
    private var frameReceiveCount = 0
    private var listenerStartTime: TimeInterval = 0
    private var hasLoggedNoFrameIdleState = false

    /// Returns false if the device couldn't be started.
    func addObserver(_ observer: MultitouchDeviceListenerDelegate) -> Bool {
        if !observers.contains(where: { $0.value === observer }) {
            observers.append(WeakObserver(value: observer))
        }
        guard start() else {
            removeObserver(observer)
            return false
        }
        return true
    }

    func removeObserver(_ observer: MultitouchDeviceListenerDelegate) {
        observers.removeAll { $0.value == nil || $0.value === observer }
        stopIfUnused()
    }

    /// Returns false if the device couldn't be started. Keeps the receiver until it is removed.
    func addFrameReceiver(_ receiver: TrackpadFrameReceiver) -> Bool {
        frameReceivers.withLock { receivers in
            if !receivers.contains(where: { $0 === receiver }) {
                receivers.append(receiver)
            }
        }
        guard start() else {
            removeFrameReceiver(receiver)
            return false
        }
        return true
    }

    func removeFrameReceiver(_ receiver: TrackpadFrameReceiver) {
        frameReceivers.withLock { $0.removeAll { $0 === receiver } }
        stopIfUnused()
    }

    /// The built-in trackpad's surface in millimetres.
    var surfaceSize: CGSize {
        let fallback = CGSize(width: 125, height: 77)
        guard let api = try? MultitouchSupportAPI.load(),
              let dimensions = api.surfaceDimensions,
              let device = device ?? api.createDefaultDevice() else { return fallback }
        defer {
            if self.device == nil { api.releaseDevice(device) }
        }
        var width: Int32 = 0
        var height: Int32 = 0
        // Reported in hundredths of a millimetre.
        guard dimensions(device, &width, &height) == 0, width > 5_000, height > 3_000 else { return fallback }
        return CGSize(width: CGFloat(width) / 100, height: CGFloat(height) / 100)
    }

    private func stopIfUnused() {
        if observers.isEmpty, frameReceivers.withLock({ $0.isEmpty }) {
            stop()
        }
    }

    /// The device stops delivering frames after sleep until it's reconnected. Any touches in
    /// progress are gone by then, so observers hear about that as every finger lifting.
    private func restartAfterWake() {
        guard isRunning else { return }
        stop()
        _ = start()
        let noTouches = TrackpadTouchFrame(touches: [], timestamp: ProcessInfo.processInfo.systemUptime, frame: 0)
        observers.forEach { $0.value?.multitouchDeviceListener(self, didReceive: noTouches) }
        frameReceivers.withLock { $0 }.forEach { $0.trackpadDidRestart() }
    }

    private func start() -> Bool {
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
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.restartAfterWake()
            }

            SuperLog.info("MultitouchDeviceListener started; device=\(String(describing: device))")
            return true
        } catch {
            SuperLog.error("MultitouchDeviceListener could not load private MultitouchSupport API", error: error)
            return false
        }
    }

    private func stop() {
        SuperLog.info("MultitouchDeviceListener.stop requested")
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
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
                pressure: touch.pressure,
                majorAxis: touch.majorAxis
            )
        }
        let copiedFrame = TrackpadTouchFrame(
            touches: copiedTouches,
            timestamp: timestamp,
            frame: Int(frame)
        )
        frameReceivers.withLock { $0 }.forEach { $0.receive(copiedFrame) }

        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }

            self.frameReceiveCount += 1
            if self.frameReceiveCount == 1 {
                SuperLog.info("MultitouchDeviceListener first frame received; touchCount=\(copiedFrame.touches.count); frame=\(copiedFrame.frame); timestamp=\(copiedFrame.timestamp)")
            }

            self.observers.forEach { $0.value?.multitouchDeviceListener(self, didReceive: copiedFrame) }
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
    let surfaceDimensions: MTDeviceGetSensorSurfaceDimensionsFunction?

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
                unregisterContactFrameCallback: optionalSymbol("MTUnregisterContactFrameCallback", from: handle),
                surfaceDimensions: optionalSymbol("MTDeviceGetSensorSurfaceDimensions", from: handle)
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
private typealias MTDeviceGetSensorSurfaceDimensionsFunction = @convention(c) (
    MTDeviceRef?,
    UnsafeMutablePointer<Int32>,
    UnsafeMutablePointer<Int32>
) -> Int32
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
