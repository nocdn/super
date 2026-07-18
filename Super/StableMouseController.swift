import CoreFoundation
import CoreGraphics
import Darwin
import Foundation
import IOKit.hid
import IOKit.hidsystem

/// Applies a gaming-friendly mouse profile only while an external mouse is present.
///
/// macOS exposes one global natural-scrolling preference for both mice and trackpads,
/// so the previous value is captured and restored as soon as the last external mouse
/// disappears. Pointer acceleration uses the same linear-tracking switch as the
/// current System Settings > Mouse > Advanced UI, while wheel acceleration is
/// explicitly disabled through the HID scroll-acceleration support parameter.
final class StableMouseController {
    private let pointerLinearPreferenceKey = "com.apple.mouse.linear"
    private let naturalScrollingPreferenceKey = "com.apple.swipescrolldirection"
    private let linearPointerParameterKey = "HIDUseLinearScalingMouseAcceleration"
    private let scrollAccelerationSupportParameterKey = "HIDSupportsScrollAcceleration"
    private let swipeScrollDirectionChangedNotification = Notification.Name(
        "SwipeScrollDirectionDidChangeNotification"
    )

    private let recoveryActiveKey = "stableMouseRecoveryActive"
    private let recoveryPointerPreferenceExistsKey = "stableMouseRecoveryPointerPreferenceExists"
    private let recoveryPointerPreferenceValueKey = "stableMouseRecoveryPointerPreferenceValue"
    private let recoveryScrollPreferenceExistsKey = "stableMouseRecoveryScrollPreferenceExists"
    private let recoveryScrollPreferenceValueKey = "stableMouseRecoveryScrollPreferenceValue"
    private let recoveryLiveLinearPointerKey = "stableMouseRecoveryLiveLinearPointer"
    private let recoveryLiveScrollAccelerationSupportedKey =
        "stableMouseRecoveryLiveScrollAccelerationSupported"
    private let recoveryLiveNaturalScrollingKey = "stableMouseRecoveryLiveNaturalScrolling"

    private let defaults: UserDefaults
    private let pointerParameters: HIDSystemParameterConnection
    private let scrollingBridge: SwipeScrollDirectionBridge
    private let scrollSpeedScaler: ScrollWheelSpeedScaler
    private var hidManager: IOHIDManager?
    private var externalMouseIDs = Set<UInt>()
    private var capturedState: CapturedMouseState?
    private var isEnabled = false
    private var isProfileApplied = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.pointerParameters = HIDSystemParameterConnection()
        self.scrollingBridge = SwipeScrollDirectionBridge()
        self.scrollSpeedScaler = ScrollWheelSpeedScaler(multiplier: 1.25)

        restoreAfterInterruptedSessionIfNeeded()
        SuperLog.info(
            "StableMouseController initialized; pointerParameterAvailable=\(pointerParameters.isAvailable); scrollBridgeAvailable=\(scrollingBridge.isAvailable)"
        )
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else {
            if enabled, hidManager == nil {
                startMonitoring()
            } else if enabled, !externalMouseIDs.isEmpty {
                applyLiveProfile()
            }
            return
        }

        isEnabled = enabled
        SuperLog.info("stable mouse controller setEnabled; enabled=\(enabled)")

        if enabled {
            startMonitoring()
        } else {
            stopMonitoring()
            restoreCapturedState(reason: "feature disabled")
        }
    }

    func prepareForTermination() {
        SuperLog.info("stable mouse controller preparing for termination")
        isEnabled = false
        stopMonitoring()
        restoreCapturedState(reason: "app termination")
    }

    private func startMonitoring() {
        guard hidManager == nil else {
            return
        }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let mouseMatch: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: Int(kHIDPage_GenericDesktop),
            kIOHIDDeviceUsageKey as String: Int(kHIDUsage_GD_Mouse)
        ]

        IOHIDManagerSetDeviceMatching(manager, mouseMatch as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(
            manager,
            { context, result, _, device in
                guard let context else {
                    return
                }
                Unmanaged<StableMouseController>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                    .mouseDidConnect(device, result: result)
            },
            context
        )
        IOHIDManagerRegisterDeviceRemovalCallback(
            manager,
            { context, result, _, device in
                guard let context else {
                    return
                }
                Unmanaged<StableMouseController>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                    .mouseDidDisconnect(device, result: result)
            },
            context
        )

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            SuperLog.error("stable mouse could not open HID manager; result=\(result)")
            return
        }

        hidManager = manager
        SuperLog.info("stable mouse HID monitoring started")
    }

    private func stopMonitoring() {
        guard let manager = hidManager else {
            externalMouseIDs.removeAll()
            return
        }

        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = nil
        externalMouseIDs.removeAll()
        SuperLog.info("stable mouse HID monitoring stopped")
    }

    private func mouseDidConnect(_ device: IOHIDDevice, result: IOReturn) {
        guard isEnabled, result == kIOReturnSuccess, !Self.isBuiltIn(device) else {
            return
        }

        let deviceID = Self.deviceID(device)
        guard externalMouseIDs.insert(deviceID).inserted else {
            return
        }

        SuperLog.info(
            "stable mouse external mouse connected; product=\(Self.productName(device)); transport=\(Self.transportName(device)); externalMouseCount=\(externalMouseIDs.count)"
        )

        if externalMouseIDs.count == 1 {
            applyStableProfile()
        } else if isProfileApplied {
            // A newly attached device can cause WindowServer to republish mouse defaults.
            applyLiveProfile()
        }
    }

    private func mouseDidDisconnect(_ device: IOHIDDevice, result: IOReturn) {
        guard isEnabled else {
            return
        }

        let deviceID = Self.deviceID(device)
        guard externalMouseIDs.remove(deviceID) != nil else {
            return
        }

        SuperLog.info(
            "stable mouse external mouse disconnected; product=\(Self.productName(device)); result=\(result); externalMouseCount=\(externalMouseIDs.count)"
        )

        if externalMouseIDs.isEmpty {
            restoreCapturedState(reason: "last external mouse disconnected")
        }
    }

    private func applyStableProfile() {
        guard !isProfileApplied else {
            applyLiveProfile()
            return
        }

        let state = CapturedMouseState(
            pointerPreference: readGlobalBooleanPreference(pointerLinearPreferenceKey),
            scrollingPreference: readGlobalBooleanPreference(naturalScrollingPreferenceKey),
            liveLinearPointer: pointerParameters.boolean(forKey: linearPointerParameterKey) ?? false,
            liveScrollAccelerationSupported: pointerParameters.boolean(
                forKey: scrollAccelerationSupportParameterKey
            ) ?? true,
            liveNaturalScrolling: scrollingBridge.currentDirection
                ?? effectiveGlobalBooleanPreference(naturalScrollingPreferenceKey, defaultValue: true)
        )

        capturedState = state
        saveRecoveryState(state)
        isProfileApplied = true
        applyLiveProfile()
        SuperLog.info(
            "stable mouse profile applied; capturedPointerPreference=\(state.pointerPreference.logDescription); capturedScrollPreference=\(state.scrollingPreference.logDescription); capturedLiveLinear=\(state.liveLinearPointer); capturedScrollAccelerationSupported=\(state.liveScrollAccelerationSupported); capturedLiveNaturalScroll=\(state.liveNaturalScrolling)"
        )
    }

    private func applyLiveProfile() {
        guard isEnabled, !externalMouseIDs.isEmpty else {
            return
        }

        let scrollSpeedResult = scrollSpeedScaler.setEnabled(true)
        writeGlobalBooleanPreference(pointerLinearPreferenceKey, value: true)
        let pointerResult = pointerParameters.setBoolean(true, forKey: linearPointerParameterKey)
        let scrollAccelerationResult = pointerParameters.setBoolean(
            false,
            forKey: scrollAccelerationSupportParameterKey
        )

        let scrollResult = scrollingBridge.setDirection(natural: false)
        if !scrollResult {
            writeGlobalBooleanPreference(naturalScrollingPreferenceKey, value: false)
        }
        notifyScrollDirectionChanged()

        let verifiedLinearPointer = pointerParameters.boolean(
            forKey: linearPointerParameterKey
        ) == true
        let verifiedScrollAccelerationDisabled = pointerParameters.boolean(
            forKey: scrollAccelerationSupportParameterKey
        ) == false
        let verifiedTraditionalScrolling = scrollingBridge.currentDirection == false

        if verifiedLinearPointer,
           verifiedScrollAccelerationDisabled,
           verifiedTraditionalScrolling {
            SuperLog.info(
                "stable mouse live profile verified; linearPointer=true; scrollAcceleration=false; naturalScrolling=false"
            )
        } else {
            SuperLog.error(
                "stable mouse live profile verification failed; linearPointer=\(verifiedLinearPointer); scrollAccelerationDisabled=\(verifiedScrollAccelerationDisabled); traditionalScrolling=\(verifiedTraditionalScrolling)"
            )
        }

        if scrollSpeedResult {
            SuperLog.info("stable mouse constant scroll-speed boost verified; multiplier=1.25")
        } else {
            SuperLog.warning(
                "stable mouse could not start its constant scroll-speed boost; Accessibility permission may still be pending"
            )
        }

        SuperLog.info(
            "stable mouse live profile refreshed; linearPointerResult=\(pointerResult); scrollAccelerationDisabledResult=\(scrollAccelerationResult); traditionalScrollingResult=\(scrollResult); scrollSpeedMultiplier=1.25; scrollSpeedResult=\(scrollSpeedResult)"
        )
    }

    private func restoreCapturedState(reason: String) {
        guard isProfileApplied || defaults.bool(forKey: recoveryActiveKey) else {
            scrollSpeedScaler.setEnabled(false)
            return
        }

        let state = capturedState ?? loadRecoveryState()
        guard let state else {
            SuperLog.error("stable mouse could not restore because recovery state was missing; reason=\(reason)")
            scrollSpeedScaler.setEnabled(false)
            clearRecoveryState()
            isProfileApplied = false
            return
        }

        restore(state, reason: reason)
    }

    private func restoreAfterInterruptedSessionIfNeeded() {
        guard defaults.bool(forKey: recoveryActiveKey) else {
            return
        }

        guard let state = loadRecoveryState() else {
            SuperLog.error("stable mouse found an incomplete recovery record; clearing it")
            clearRecoveryState()
            return
        }

        restore(state, reason: "interrupted previous session")
    }

    private func restore(_ state: CapturedMouseState, reason: String) {
        scrollSpeedScaler.setEnabled(false)

        // Set live state first because the scrolling bridge also persists its value.
        let scrollResult = scrollingBridge.setDirection(natural: state.liveNaturalScrolling)
        let pointerResult = pointerParameters.setBoolean(
            state.liveLinearPointer,
            forKey: linearPointerParameterKey
        )
        let scrollAccelerationResult = pointerParameters.setBoolean(
            state.liveScrollAccelerationSupported,
            forKey: scrollAccelerationSupportParameterKey
        )

        restoreGlobalBooleanPreference(pointerLinearPreferenceKey, snapshot: state.pointerPreference)
        restoreGlobalBooleanPreference(naturalScrollingPreferenceKey, snapshot: state.scrollingPreference)
        notifyScrollDirectionChanged()

        capturedState = nil
        isProfileApplied = false
        clearRecoveryState()
        SuperLog.info(
            "stable mouse previous settings restored; reason=\(reason); linearPointerResult=\(pointerResult); scrollAccelerationResult=\(scrollAccelerationResult); naturalScrollingResult=\(scrollResult)"
        )
    }

    private func readGlobalBooleanPreference(_ key: String) -> BooleanPreferenceSnapshot {
        guard let value = CFPreferencesCopyValue(
            key as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            return BooleanPreferenceSnapshot(exists: false, value: false)
        }

        return BooleanPreferenceSnapshot(
            exists: true,
            value: (value as? NSNumber)?.boolValue ?? false
        )
    }

    private func effectiveGlobalBooleanPreference(_ key: String, defaultValue: Bool) -> Bool {
        let snapshot = readGlobalBooleanPreference(key)
        return snapshot.exists ? snapshot.value : defaultValue
    }

    private func writeGlobalBooleanPreference(_ key: String, value: Bool) {
        CFPreferencesSetValue(
            key as CFString,
            value as CFBoolean,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        synchronizeGlobalPreferences(key: key)
    }

    private func restoreGlobalBooleanPreference(_ key: String, snapshot: BooleanPreferenceSnapshot) {
        CFPreferencesSetValue(
            key as CFString,
            snapshot.exists ? snapshot.value as CFBoolean : nil,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        synchronizeGlobalPreferences(key: key)
    }

    private func synchronizeGlobalPreferences(key: String) {
        let succeeded = CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        if !succeeded {
            SuperLog.error("stable mouse could not synchronize global preference; key=\(key)")
        }
    }

    private func notifyScrollDirectionChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            swipeScrollDirectionChangedNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func saveRecoveryState(_ state: CapturedMouseState) {
        defaults.set(state.pointerPreference.exists, forKey: recoveryPointerPreferenceExistsKey)
        defaults.set(state.pointerPreference.value, forKey: recoveryPointerPreferenceValueKey)
        defaults.set(state.scrollingPreference.exists, forKey: recoveryScrollPreferenceExistsKey)
        defaults.set(state.scrollingPreference.value, forKey: recoveryScrollPreferenceValueKey)
        defaults.set(state.liveLinearPointer, forKey: recoveryLiveLinearPointerKey)
        defaults.set(
            state.liveScrollAccelerationSupported,
            forKey: recoveryLiveScrollAccelerationSupportedKey
        )
        defaults.set(state.liveNaturalScrolling, forKey: recoveryLiveNaturalScrollingKey)
        // Write the marker last so a partial record is never treated as recoverable.
        defaults.set(true, forKey: recoveryActiveKey)
    }

    private func loadRecoveryState() -> CapturedMouseState? {
        guard defaults.object(forKey: recoveryPointerPreferenceExistsKey) != nil,
              defaults.object(forKey: recoveryPointerPreferenceValueKey) != nil,
              defaults.object(forKey: recoveryScrollPreferenceExistsKey) != nil,
              defaults.object(forKey: recoveryScrollPreferenceValueKey) != nil,
              defaults.object(forKey: recoveryLiveLinearPointerKey) != nil,
              defaults.object(forKey: recoveryLiveScrollAccelerationSupportedKey) != nil,
              defaults.object(forKey: recoveryLiveNaturalScrollingKey) != nil else {
            return nil
        }

        return CapturedMouseState(
            pointerPreference: BooleanPreferenceSnapshot(
                exists: defaults.bool(forKey: recoveryPointerPreferenceExistsKey),
                value: defaults.bool(forKey: recoveryPointerPreferenceValueKey)
            ),
            scrollingPreference: BooleanPreferenceSnapshot(
                exists: defaults.bool(forKey: recoveryScrollPreferenceExistsKey),
                value: defaults.bool(forKey: recoveryScrollPreferenceValueKey)
            ),
            liveLinearPointer: defaults.bool(forKey: recoveryLiveLinearPointerKey),
            liveScrollAccelerationSupported: defaults.bool(
                forKey: recoveryLiveScrollAccelerationSupportedKey
            ),
            liveNaturalScrolling: defaults.bool(forKey: recoveryLiveNaturalScrollingKey)
        )
    }

    private func clearRecoveryState() {
        defaults.removeObject(forKey: recoveryActiveKey)
        defaults.removeObject(forKey: recoveryPointerPreferenceExistsKey)
        defaults.removeObject(forKey: recoveryPointerPreferenceValueKey)
        defaults.removeObject(forKey: recoveryScrollPreferenceExistsKey)
        defaults.removeObject(forKey: recoveryScrollPreferenceValueKey)
        defaults.removeObject(forKey: recoveryLiveLinearPointerKey)
        defaults.removeObject(forKey: recoveryLiveScrollAccelerationSupportedKey)
        defaults.removeObject(forKey: recoveryLiveNaturalScrollingKey)
    }

    private static func isBuiltIn(_ device: IOHIDDevice) -> Bool {
        guard let value = IOHIDDeviceGetProperty(device, kIOHIDBuiltInKey as CFString) else {
            return false
        }
        return (value as? NSNumber)?.boolValue ?? false
    }

    private static func deviceID(_ device: IOHIDDevice) -> UInt {
        UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
    }

    private static func productName(_ device: IOHIDDevice) -> String {
        (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "unknown"
    }

    private static func transportName(_ device: IOHIDDevice) -> String {
        (IOHIDDeviceGetProperty(device, kIOHIDTransportKey as CFString) as? String) ?? "unknown"
    }
}

private struct BooleanPreferenceSnapshot {
    let exists: Bool
    let value: Bool

    var logDescription: String {
        exists ? String(value) : "unset"
    }
}

private struct CapturedMouseState {
    let pointerPreference: BooleanPreferenceSnapshot
    let scrollingPreference: BooleanPreferenceSnapshot
    let liveLinearPointer: Bool
    let liveScrollAccelerationSupported: Bool
    let liveNaturalScrolling: Bool
}

/// Applies a fixed multiplier to each Quartz scroll delta. The HID velocity curve
/// remains disabled, so this changes only the base distance and never makes faster
/// wheel movement scale differently from slower wheel movement.
private final class ScrollWheelSpeedScaler {
    private let multiplier: Double
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var integerRemainders: [UInt32: Double] = [:]
    private var integerDirections: [UInt32: FloatingPointSign] = [:]

    var isEnabled: Bool {
        guard let eventTap else {
            return false
        }
        return CGEvent.tapIsEnabled(tap: eventTap)
    }

    init(multiplier: Double) {
        self.multiplier = multiplier
    }

    deinit {
        stop()
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        if enabled {
            return start()
        }

        stop()
        return true
    }

    private func start() -> Bool {
        if let eventTap {
            if !CGEvent.tapIsEnabled(tap: eventTap) {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return CGEvent.tapIsEnabled(tap: eventTap)
        }

        let scrollWheelMask = CGEventMask(1) << CGEventType.scrollWheel.rawValue
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let newEventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: scrollWheelMask,
            callback: { _, type, event, context in
                guard let context else {
                    return Unmanaged.passUnretained(event)
                }

                let scaler = Unmanaged<ScrollWheelSpeedScaler>
                    .fromOpaque(context)
                    .takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let eventTap = scaler.eventTap {
                        CGEvent.tapEnable(tap: eventTap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }

                guard type == .scrollWheel else {
                    return Unmanaged.passUnretained(event)
                }

                scaler.scaleScrollEvent(event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: context
        ) else {
            SuperLog.error("stable mouse could not create scroll-speed event tap")
            return false
        }

        guard let newRunLoopSource = CFMachPortCreateRunLoopSource(
            kCFAllocatorDefault,
            newEventTap,
            0
        ) else {
            CFMachPortInvalidate(newEventTap)
            SuperLog.error("stable mouse could not create scroll-speed run-loop source")
            return false
        }

        eventTap = newEventTap
        runLoopSource = newRunLoopSource
        CFRunLoopAddSource(
            CFRunLoopGetMain(),
            newRunLoopSource,
            CFRunLoopMode.commonModes
        )
        CGEvent.tapEnable(tap: newEventTap, enable: true)

        guard CGEvent.tapIsEnabled(tap: newEventTap) else {
            stop()
            SuperLog.error("stable mouse scroll-speed event tap did not enable")
            return false
        }

        return true
    }

    private func stop() {
        if let runLoopSource {
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                runLoopSource,
                CFRunLoopMode.commonModes
            )
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }

        runLoopSource = nil
        eventTap = nil
        integerRemainders.removeAll()
        integerDirections.removeAll()
    }

    private func scaleScrollEvent(_ event: CGEvent) {
        let lineFields: [CGEventField] = [
            .scrollWheelEventDeltaAxis1,
            .scrollWheelEventDeltaAxis2,
            .scrollWheelEventDeltaAxis3
        ]
        let fixedPointFields: [CGEventField] = [
            .scrollWheelEventFixedPtDeltaAxis1,
            .scrollWheelEventFixedPtDeltaAxis2,
            .scrollWheelEventFixedPtDeltaAxis3
        ]
        let pixelFields: [CGEventField] = [
            .scrollWheelEventPointDeltaAxis1,
            .scrollWheelEventPointDeltaAxis2,
            .scrollWheelEventPointDeltaAxis3
        ]
        let acceleratedFields: [CGEventField] = [
            .scrollWheelEventAcceleratedDeltaAxis1,
            .scrollWheelEventAcceleratedDeltaAxis2
        ]

        // Capture all representations first. Setting the line delta can cause Quartz
        // to regenerate its fixed-point and pixel fields, so each representation is
        // then explicitly restored to the same constant multiplier.
        let lineValues = lineFields.map { event.getIntegerValueField($0) }
        let fixedPointValues = fixedPointFields.map { event.getDoubleValueField($0) }
        let pixelValues = pixelFields.map { event.getIntegerValueField($0) }
        let acceleratedValues = acceleratedFields.map { event.getDoubleValueField($0) }

        for (field, value) in zip(lineFields, lineValues) {
            setScaledInteger(value, field: field, on: event)
        }
        for (field, value) in zip(fixedPointFields, fixedPointValues) where value != 0 {
            event.setDoubleValueField(field, value: value * multiplier)
        }
        for (field, value) in zip(pixelFields, pixelValues) {
            setScaledInteger(value, field: field, on: event)
        }
        for (field, value) in zip(acceleratedFields, acceleratedValues) where value != 0 {
            event.setDoubleValueField(field, value: value * multiplier)
        }
    }

    private func setScaledInteger(_ value: Int64, field: CGEventField, on event: CGEvent) {
        guard value != 0 else {
            return
        }

        let key = field.rawValue
        let direction = Double(value).sign
        if integerDirections[key] != direction {
            integerDirections[key] = direction
            integerRemainders[key] = 0
        }

        let exactValue = (Double(value) * multiplier) + (integerRemainders[key] ?? 0)
        let scaledValue = Int64(exactValue.rounded(.towardZero))
        integerRemainders[key] = exactValue - Double(scaledValue)
        event.setIntegerValueField(field, value: scaledValue)
    }
}

/// Current macOS ships these functions in PreferencePanesSupport and uses them to
/// update scroll direction immediately. They are loaded dynamically so a future OS
/// can fail gracefully instead of making Super unable to launch.
private final class SwipeScrollDirectionBridge {
    private typealias Getter = @convention(c) () -> Bool
    private typealias Setter = @convention(c) (Bool) -> Void

    private let handle: UnsafeMutableRawPointer?
    private let getter: Getter?
    private let setter: Setter?

    var isAvailable: Bool {
        getter != nil && setter != nil
    }

    var currentDirection: Bool? {
        getter?()
    }

    init() {
        let path = "/System/Library/PrivateFrameworks/PreferencePanesSupport.framework/PreferencePanesSupport"
        let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL)
        self.handle = handle

        if let getterSymbol = handle.flatMap({ dlsym($0, "swipeScrollDirection") }) {
            self.getter = unsafeBitCast(getterSymbol, to: Getter.self)
        } else {
            self.getter = nil
        }

        if let setterSymbol = handle.flatMap({ dlsym($0, "setSwipeScrollDirection") }) {
            self.setter = unsafeBitCast(setterSymbol, to: Setter.self)
        } else {
            self.setter = nil
        }
    }

    deinit {
        if let handle {
            dlclose(handle)
        }
    }

    @discardableResult
    func setDirection(natural: Bool) -> Bool {
        guard let setter else {
            return false
        }
        setter(natural)
        return true
    }
}

/// A live connection to the user-session IOHIDSystem parameter store.
private final class HIDSystemParameterConnection {
    private var connection: io_connect_t = 0

    var isAvailable: Bool {
        connection != 0
    }

    init() {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching(kIOHIDSystemClass)
        )
        guard service != IO_OBJECT_NULL else {
            return
        }
        defer { IOObjectRelease(service) }

        let result = IOServiceOpen(
            service,
            mach_task_self_,
            UInt32(kIOHIDParamConnectType),
            &connection
        )
        if result != kIOReturnSuccess {
            connection = 0
            SuperLog.error("stable mouse could not open IOHIDSystem parameter connection; result=\(result)")
        }
    }

    deinit {
        if connection != 0 {
            IOServiceClose(connection)
        }
    }

    func boolean(forKey key: String) -> Bool? {
        guard connection != 0 else {
            return nil
        }

        var value: Unmanaged<CFTypeRef>?
        let result = IOHIDCopyCFTypeParameter(connection, key as CFString, &value)
        guard result == kIOReturnSuccess, let value else {
            return nil
        }

        return (value.takeRetainedValue() as? NSNumber)?.boolValue
    }

    @discardableResult
    func setBoolean(_ value: Bool, forKey key: String) -> Bool {
        guard connection != 0 else {
            return false
        }

        return IOHIDSetCFTypeParameter(
            connection,
            key as CFString,
            value ? kCFBooleanTrue : kCFBooleanFalse
        ) == kIOReturnSuccess
    }
}
