import AppKit
import AudioToolbox
import CoreAudio
import IOKit.pwr_mgt

/// Volume and mute of the current sound output or input.
enum SoundControl {
    enum Direction {
        case output
        case input
    }

    /// 0 to 1, or nil if the current output has no volume of its own, like many HDMI displays.
    static var volume: Float? {
        guard let device = defaultDevice(.output) else { return nil }
        return get(Float32(0), kAudioHardwareServiceDeviceProperty_VirtualMainVolume, .output, on: device)
    }

    static func setVolume(_ volume: Float) -> Bool {
        guard let device = defaultDevice(.output) else { return false }
        return set(
            Float32(min(max(volume, 0), 1)),
            kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            .output,
            on: device
        )
    }

    static func isMuted(_ direction: Direction) -> Bool? {
        guard let device = defaultDevice(direction) else { return nil }
        return get(UInt32(0), kAudioDevicePropertyMute, direction, on: device).map { $0 != 0 }
    }

    static func setMuted(_ isMuted: Bool, _ direction: Direction) -> Bool {
        guard let device = defaultDevice(direction) else { return false }
        return set(UInt32(isMuted ? 1 : 0), kAudioDevicePropertyMute, direction, on: device)
    }

    private static func defaultDevice(_ direction: Direction) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: direction == .output
                ? kAudioHardwarePropertyDefaultOutputDevice
                : kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device
        )
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }

    private static func address(
        _ selector: AudioObjectPropertySelector,
        _ direction: Direction
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: direction == .output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func get<Value: BitwiseCopyable>(
        _ placeholder: Value,
        _ selector: AudioObjectPropertySelector,
        _ direction: Direction,
        on device: AudioObjectID
    ) -> Value? {
        var address = address(selector, direction)
        var value = placeholder
        var size = UInt32(MemoryLayout<Value>.size)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func set<Value: BitwiseCopyable>(
        _ value: Value,
        _ selector: AudioObjectPropertySelector,
        _ direction: Direction,
        on device: AudioObjectID
    ) -> Bool {
        var address = address(selector, direction)
        var isSettable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectIsPropertySettable(device, &address, &isSettable) == noErr,
              isSettable.boolValue else { return false }
        var value = value
        return AudioObjectSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<Value>.size), &value
        ) == noErr
    }
}

/// Presses the play, next and previous keys, so whatever app they would control responds.
enum MediaKey: Int {
    case playPause = 16
    case next = 17
    case previous = 18

    func press() {
        for isDown in [true, false] {
            let state = isDown ? 0xA : 0xB
            NSEvent.otherEvent(
                with: .systemDefined,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 8,
                data1: rawValue << 16 | state << 8,
                data2: -1
            )?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}

/// The built-in display's ordinary brightness. macOS only offers this privately.
enum DisplayBrightness {
    /// Returns the new level, 0 to 1, or nil if the display's brightness can't be changed.
    static func change(by step: Float) -> Float? {
        let display = builtInDisplay ?? CGMainDisplayID()
        var level: Float = 0
        guard let getBrightness, let setBrightness, getBrightness(display, &level) == 0 else { return nil }
        // Not all the way to 0, which turns the picture off.
        let changed = min(max(level + step, 0.05), 1)
        return setBrightness(display, changed) == 0 ? changed : nil
    }

    private static var builtInDisplay: CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    private static let library = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    private static let getBrightness = privateFunction(
        "DisplayServicesGetBrightness",
        in: library,
        as: (@convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32).self
    )
    private static let setBrightness = privateFunction(
        "DisplayServicesSetBrightness",
        in: library,
        as: (@convention(c) (CGDirectDisplayID, Float) -> Int32).self
    )
}

/// Switches between light and dark without the Automation permission the public route needs.
/// Leaves the "Auto" appearance setting on if it is on.
enum SystemAppearance {
    static func toggleDarkMode() -> Bool {
        guard let isDark, let setDark else { return false }
        let wasAutomatic = switchesAutomatically?() ?? false
        setDark(!isDark())
        if wasAutomatic {
            setSwitchesAutomatically?(true)
        }
        return true
    }

    private static let library = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let isDark = privateFunction(
        "SLSGetAppearanceThemeLegacy", in: library, as: (@convention(c) () -> Bool).self
    )
    private static let setDark = privateFunction(
        "SLSSetAppearanceThemeLegacy", in: library, as: (@convention(c) (Bool) -> Void).self
    )
    private static let switchesAutomatically = privateFunction(
        "SLSGetAppearanceThemeSwitchesAutomatically", in: library, as: (@convention(c) () -> Bool).self
    )
    private static let setSwitchesAutomatically = privateFunction(
        "SLSSetAppearanceThemeSwitchesAutomatically", in: library, as: (@convention(c) (Bool) -> Void).self
    )
}

/// Locks the screen the way the Apple menu does.
///
/// macOS has no public API for this. The function below is what Apple's own
/// menu items call; if it ever goes away or doesn't lock, the Lock Screen
/// keyboard shortcut (⌃⌘Q) is pressed instead.
enum ScreenLock {
    static var isLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    static func lock() {
        if let lockImmediately {
            SuperLog.info("locking the screen")
            lockImmediately()
        } else {
            SuperLog.warning("the screen lock function is unavailable; pressing Control-Command-Q instead")
            pressLockShortcut()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard !isLocked else { return }
            SuperLog.warning("the screen did not lock; pressing Control-Command-Q")
            pressLockShortcut()
        }
    }

    private static let lockImmediately = privateFunction(
        "SACLockScreenImmediate",
        in: "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login",
        as: (@convention(c) () -> Void).self
    )

    private static func pressLockShortcut() {
        let qKey: CGKeyCode = 12
        for isDown in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: qKey, keyDown: isDown) else { return }
            event.flags = [.maskControl, .maskCommand]
            event.post(tap: .cghidEventTap)
        }
    }
}

enum PowerControl {
    /// False if macOS refused, for example because No Sleep is on.
    static func sleepMac() -> Bool {
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        guard port != 0 else { return false }
        defer { IOServiceClose(port) }
        return IOPMSleepSystem(port) == kIOReturnSuccess
    }

    static func turnDisplayOff() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        do {
            try process.run()
        } catch {
            SuperLog.error("could not turn the display off", error: error)
        }
    }
}

/// Parts of macOS that are apps of their own and open like any other.
enum SystemApp: String {
    case missionControl = "com.apple.exposelauncher"
    case screenshot = "com.apple.screenshot.launcher"
    case screenSaver = "com.apple.ScreenSaver.Engine"

    func open(arguments: [String] = []) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawValue) else {
            SuperLog.error("could not find the system app; bundleIdentifier=\(rawValue)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}

private func privateFunction<Function>(_ name: String, in library: String, as type: Function.Type) -> Function? {
    guard let handle = dlopen(library, RTLD_LAZY), let symbol = dlsym(handle, name) else { return nil }
    return unsafeBitCast(symbol, to: type)
}
